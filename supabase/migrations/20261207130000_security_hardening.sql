-- 安全加固(2026-12-07 全面审查)。全部幂等,可重复执行。
-- 每一项都对应一个已在线上核实的问题:
--  1) 注册触发器采信用户可控的 raw_user_meta_data.role:公开注册开着时可直接注册成 super_admin。
--  2) profiles:admin 可直接 DELETE / INSERT profile → 踢掉超管或给自己能登录的账号插一行 super_admin。
--  3) 函数执行权:未登录(anon)可执行 public 下全部 SECURITY DEFINER 函数;其中
--     expire_coverage_assignments 的门控对 anon 失效(auth.uid() 为 null 直接放行)。
--  4) availability:志愿者可给自己没负责的组写「不可用」→ 周六生成补位请求 → 认领后进入任意组看学生名单。
--  5) coverage_requests:志愿者可绕过 claim_coverage 直接 UPDATE(标成自己已补位、改 group_id / 周次)。
--  6) 外键:删组 / 删班级会级联删除学员、出勤和补位历史(与「只归档不删除」冲突)。
--  7) expire_coverage_assignments:周二就可能把「周一锚点」的补位删掉 → 改为该周周三(新加坡)起才过期。
--  8) claim_coverage:服务端拒绝已过去的周;同一人同周的并发认领串行化。
--  9) next_week_monday():按新加坡时区(之前按 UTC,每周一 00:00–08:00 与前端不一致)。

-- ============ 1) 新用户一律 volunteer(角色只由超管在 App 内调整) ============
create or replace function public.handle_new_user()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  insert into public.profiles (id, full_name, role, phone)
  values (
    new.id,
    coalesce(new.raw_user_meta_data ->> 'full_name', new.email, ''),
    'volunteer',
    new.raw_user_meta_data ->> 'phone'
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

-- ============ 2) profiles:客户端不可直接新增 / 删除;角色守卫覆盖 INSERT ============
-- 前端从不直接 insert/delete profiles(建号走 admin_import_volunteer,删人走 admin_delete_volunteer,
-- 二者都是 SECURITY DEFINER,不受这两条策略影响)。
drop policy if exists "profiles_insert_admin" on public.profiles;
drop policy if exists "profiles_delete_admin" on public.profiles;

create or replace function public.guard_profile_role()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  -- SQL Editor / pg_cron(无登录上下文)不受限
  if (select auth.uid()) is null then
    return new;
  end if;
  if tg_op = 'INSERT' then
    if new.role <> 'volunteer' then
      raise exception 'Only volunteer profiles can be created from the app';
    end if;
    return new;
  end if;
  if new.id is distinct from old.id then
    raise exception 'profiles.id cannot be changed';
  end if;
  if new.role is distinct from old.role then
    if not public.is_super_admin() then
      raise exception '只有超级管理员可以修改角色 (role)';
    end if;
    if old.role = 'super_admin' then
      raise exception 'A super admin cannot be demoted from the app';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_profiles_guard_role on public.profiles;
create trigger trg_profiles_guard_role
  before insert or update on public.profiles
  for each row execute function public.guard_profile_role();

-- ============ 4) availability:只能为自己「常驻负责」的组回复 ============
create or replace function public.is_roster_of_group(p_group_id uuid)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.assignments
    where group_id = p_group_id
      and volunteer_id = (select auth.uid())
      and coverage_week is null
  );
$$;

drop policy if exists "availability_insert_self" on public.availability;
create policy "availability_insert_self" on public.availability
  for insert to authenticated
  with check (volunteer_id = (select auth.uid()) and public.is_roster_of_group(group_id));

drop policy if exists "availability_update_self" on public.availability;
create policy "availability_update_self" on public.availability
  for update to authenticated
  using (volunteer_id = (select auth.uid()))
  with check (volunteer_id = (select auth.uid()) and public.is_roster_of_group(group_id));

-- ============ 5) 认领只走 claim_coverage RPC ============
drop policy if exists "coverage_update_claim" on public.coverage_requests;

-- ============ 6) 删组 / 删班级不再级联删除历史 ============
-- 学员:组被删 → 变成「无组」(与 drop 相同),学员本人与出勤保留。
alter table public.students drop constraint if exists students_group_id_fkey;
alter table public.students
  add constraint students_group_id_fkey foreign key (group_id)
  references public.groups (id) on delete set null;
-- 有出勤 / 补位历史的组不能被删(应改为隐藏 groups.is_active = false)。
alter table public.attendance_records drop constraint if exists attendance_records_group_id_fkey;
alter table public.attendance_records
  add constraint attendance_records_group_id_fkey foreign key (group_id)
  references public.groups (id) on delete restrict;
alter table public.coverage_requests drop constraint if exists coverage_requests_group_id_fkey;
alter table public.coverage_requests
  add constraint coverage_requests_group_id_fkey foreign key (group_id)
  references public.groups (id) on delete restrict;

-- ============ 7) 补位到该周周三(新加坡)才过期 ============
-- coverage_week 是周一锚点;周二班当周周二才上课,所以不能用 "< current_date"。
-- cron 在周三 09:00(新加坡)运行:周一 + 2 天 = 周三 → 正好过期,行为不变。
create or replace function public.expire_coverage_assignments()
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  n integer := 0;
  today_sg date := (now() at time zone 'Asia/Singapore')::date;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  insert into public.assignment_history
    (week_start_date, source, group_id, group_name, class_name, volunteer_id, volunteer_name, volunteer_email)
  select a.coverage_week, 'coverage', g.id, g.name, c.name, a.volunteer_id, p.full_name, u.email
  from public.assignments a
  join public.groups   g on g.id = a.group_id
  join public.cohorts  c on c.id = g.cohort_id
  left join public.profiles p on p.id = a.volunteer_id
  left join auth.users      u on u.id = a.volunteer_id
  where a.coverage_week is not null and a.coverage_week + 2 <= today_sg;

  delete from public.assignments
  where coverage_week is not null and coverage_week + 2 <= today_sg;
  get diagnostics n = row_count;
  return n;
end;
$$;

-- ============ 8) 认领:拒绝已过去的周;同人同周并发串行 ============
create or replace function public.claim_coverage(p_request_id uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  req public.coverage_requests;
begin
  if uid is null then
    raise exception 'Not authenticated';
  end if;

  select * into req from public.coverage_requests where id = p_request_id for update;
  if not found then
    raise exception 'Coverage request not found';
  end if;
  if req.status <> 'open' then
    raise exception 'This request is already covered';
  end if;
  -- 该周周三(新加坡)起视为已过去(与补位过期时间一致)
  if req.week_start_date + 2 <= (now() at time zone 'Asia/Singapore')::date then
    raise exception 'This week has already passed';
  end if;

  -- 同一志愿者同一周的认领串行化,避免两个并发请求都通过「每周一个」检查
  perform pg_advisory_xact_lock(hashtextextended(uid::text || ':' || req.week_start_date::text, 0));

  -- 每人每周最多认领一个补位组
  if exists (
    select 1 from public.assignments a
    where a.volunteer_id = uid and a.coverage_week = req.week_start_date
  ) then
    raise exception 'You can only cover one group per week';
  end if;

  update public.coverage_requests
    set status = 'covered', covered_by = uid
    where id = p_request_id;

  insert into public.assignments (group_id, volunteer_id, coverage_week)
    values (req.group_id, uid, req.week_start_date)
    on conflict (group_id, volunteer_id) do nothing;
end;
$$;

-- ============ 9) 下周一按新加坡时区 ============
-- cron 在 UTC 12:00 / 15:00(新加坡 20:00 / 23:00)运行,两个时区同一天,结果不变。
create or replace function public.next_week_monday()
returns date
language sql stable set search_path = ''
as $$
  select (date_trunc('week', now() at time zone 'Asia/Singapore') + interval '7 days')::date;
$$;

-- ============ 3) 函数执行权(放最后:覆盖本迁移里新建 / 重建的函数) ============
-- 未登录(anon)不需要执行任何函数(所有 RLS 策略都是 TO authenticated)。
revoke execute on all functions in schema public from public, anon;
-- 前端调用的 RPC + RLS 策略里用到的判断函数:显式授予已登录用户(各函数内部仍有 is_admin / is_super_admin 门控)
grant execute on function
  public.is_admin(),
  public.is_super_admin(),
  public.is_assigned_to_group(uuid),
  public.is_roster_of_group(uuid),
  public.get_group_students(uuid),
  public.claim_coverage(uuid),
  public.admin_assign_volunteer(uuid, uuid),
  public.admin_clear_assignments(),
  public.admin_delete_volunteer(uuid),
  public.admin_import_volunteer(text, text, text, text, uuid),
  public.admin_reopen_coverage(uuid),
  public.admin_volunteer_activity(),
  public.run_weekly_availability_check(boolean, text),
  public.run_summarize_coverage(boolean, text)
to authenticated;
-- 只给 pg_cron 用的维护函数:已登录用户也不需要(cron 以 postgres 身份运行,不受影响)
revoke execute on function
  public.expire_coverage_assignments(),
  public.clear_manual_assignments(),
  public.clear_group_check_marks()
from authenticated;

-- 有用的外键索引(Supabase 性能顾问报出)
create index if not exists idx_availability_group on public.availability (group_id);
create index if not exists idx_coverage_covered_by on public.coverage_requests (covered_by);
