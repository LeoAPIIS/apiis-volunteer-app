-- APIIS 志愿者管理 — 一次性应用全部迁移（SQL Editor 便捷版，仅用于全新项目）
-- 已部署的库请只跑新迁移。pg_cron 见 pg_cron_setup.sql；邮件见 email_setup.sql；建超管见 make_admin.sql。

-- ===== 20260617090000_initial_schema.sql =====
-- APIIS 志愿者管理 — 初始 schema（表、约束、索引）
-- 函数/触发器见 ..._functions_triggers.sql；RLS 策略见 ..._rls_policies.sql

create extension if not exists pgcrypto with schema extensions;

-- profiles：用户资料，1:1 关联 auth.users
create table public.profiles (
  id         uuid primary key references auth.users (id) on delete cascade,
  full_name  text not null default '',
  role       text not null default 'volunteer' check (role in ('admin', 'volunteer')),
  phone      text,
  created_at timestamptz not null default now()
);

-- cohorts：学期 / 期次
create table public.cohorts (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  start_date date,
  end_date   date,
  is_active  boolean not null default true,
  created_at timestamptz not null default now()
);

-- groups：Zoom 小组
create table public.groups (
  id          uuid primary key default gen_random_uuid(),
  cohort_id   uuid not null references public.cohorts (id) on delete cascade,
  name        text not null,
  zoom_link   text,
  meeting_day text,                       -- 上课日，如 'Monday'
  created_at  timestamptz not null default now()
);

-- students：学员
create table public.students (
  id         uuid primary key default gen_random_uuid(),
  group_id   uuid not null references public.groups (id) on delete cascade,
  full_name  text not null,
  email      text,
  created_at timestamptz not null default now()
);

-- assignments：小组 ↔ 志愿者 分配关系
create table public.assignments (
  id           uuid primary key default gen_random_uuid(),
  group_id     uuid not null references public.groups (id) on delete cascade,
  volunteer_id uuid not null references public.profiles (id) on delete cascade,
  assigned_at  timestamptz not null default now(),
  unique (group_id, volunteer_id)
);

-- attendance_records：出勤与表现记录（核心表）
create table public.attendance_records (
  id           uuid primary key default gen_random_uuid(),
  group_id     uuid not null references public.groups (id) on delete cascade,
  student_id   uuid not null references public.students (id) on delete cascade,
  volunteer_id uuid references public.profiles (id) on delete set null,  -- 填写人
  session_date date not null,
  attended     boolean not null default false,
  video_on     boolean not null default false,
  contributed  boolean not null default false,
  notes        text,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  -- 一个学员在某次课只有一条记录 → 支持「存在则更新」的 upsert
  unique (student_id, session_date)
);

-- availability：每周可用性回馈
create table public.availability (
  id            uuid primary key default gen_random_uuid(),
  volunteer_id  uuid not null references public.profiles (id) on delete cascade,
  week_start_date date not null,          -- 该周的周一日期
  is_available  boolean,                  -- null = 尚未回复
  responded_at  timestamptz,
  created_at    timestamptz not null default now(),
  unique (volunteer_id, week_start_date)
);

-- coverage_requests：补位请求
create table public.coverage_requests (
  id             uuid primary key default gen_random_uuid(),
  group_id       uuid not null references public.groups (id) on delete cascade,
  week_start_date date not null,
  reason         text,
  status         text not null default 'open' check (status in ('open', 'covered')),
  covered_by     uuid references public.profiles (id) on delete set null,
  created_at     timestamptz not null default now(),
  unique (group_id, week_start_date)
);

-- notifications：站内通知
create table public.notifications (
  id           uuid primary key default gen_random_uuid(),
  recipient_id uuid not null references public.profiles (id) on delete cascade,
  type         text not null check (type in ('weekly_check', 'coverage_request', 'general')),
  title        text not null,
  body         text,
  is_read      boolean not null default false,
  related_id   uuid,                      -- 关联的 coverage_request 等（保持灵活，不加 FK）
  created_at   timestamptz not null default now()
);

-- 索引：RLS 子查询与常见过滤会用到
create index idx_groups_cohort           on public.groups (cohort_id);
create index idx_students_group          on public.students (group_id);
create index idx_assignments_volunteer   on public.assignments (volunteer_id);
create index idx_assignments_group       on public.assignments (group_id);
create index idx_attendance_group        on public.attendance_records (group_id);
create index idx_attendance_student      on public.attendance_records (student_id);
create index idx_attendance_session_date on public.attendance_records (session_date);
create index idx_availability_volunteer  on public.availability (volunteer_id);
create index idx_availability_week       on public.availability (week_start_date);
create index idx_coverage_status         on public.coverage_requests (status);
create index idx_coverage_week           on public.coverage_requests (week_start_date);
create index idx_notifications_recipient on public.notifications (recipient_id);


-- ===== 20260617090100_functions_triggers.sql =====
-- APIIS 志愿者管理 — 辅助函数与触发器

-- 当前用户是否 admin。
-- SECURITY DEFINER + 固定 search_path：以函数属主(postgres，具 BYPASSRLS)身份读取，
-- 因此即便在 profiles 自身的 RLS 策略中调用也不会触发递归。
create or replace function public.is_admin()
returns boolean
language sql
security definer
stable
set search_path = ''
as $$
  select exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role = 'admin'
  );
$$;

-- 当前用户是否被分配到某小组（含补位产生的临时分配）。
create or replace function public.is_assigned_to_group(p_group_id uuid)
returns boolean
language sql
security definer
stable
set search_path = ''
as $$
  select exists (
    select 1 from public.assignments
    where group_id = p_group_id and volunteer_id = (select auth.uid())
  );
$$;

-- 新用户注册时自动创建 profile（默认志愿者；可由 user metadata 指定 role/full_name/phone）。
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, full_name, role, phone)
  values (
    new.id,
    coalesce(new.raw_user_meta_data ->> 'full_name', new.email, ''),
    coalesce(new.raw_user_meta_data ->> 'role', 'volunteer'),
    new.raw_user_meta_data ->> 'phone'
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- 维护 attendance_records.updated_at
create or replace function public.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

create trigger trg_attendance_updated_at
  before update on public.attendance_records
  for each row execute function public.set_updated_at();

-- 防止非管理员修改自己的 role（防止越权提权）。
create or replace function public.guard_profile_role()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if (new.role is distinct from old.role) and not public.is_admin() then
    raise exception '只有管理员可以修改角色 (role)';
  end if;
  return new;
end;
$$;

create trigger trg_profiles_guard_role
  before update on public.profiles
  for each row execute function public.guard_profile_role();

-- 策略中会用到这两个辅助函数，确保 authenticated 可执行
grant execute on function public.is_admin() to anon, authenticated;
grant execute on function public.is_assigned_to_group(uuid) to anon, authenticated;


-- ===== 20260617090200_rls_policies.sql =====
-- APIIS 志愿者管理 — 启用 RLS 并定义策略
-- 角色：admin（管理员，全权）、volunteer（志愿者，按分配/归属受限）
-- anon（未登录）无任何策略 → 默认拒绝。

alter table public.profiles           enable row level security;
alter table public.cohorts            enable row level security;
alter table public.groups             enable row level security;
alter table public.students           enable row level security;
alter table public.assignments        enable row level security;
alter table public.attendance_records enable row level security;
alter table public.availability       enable row level security;
alter table public.coverage_requests  enable row level security;
alter table public.notifications      enable row level security;

-- ============================== profiles ==============================
create policy "profiles_select_self_or_admin" on public.profiles
  for select to authenticated
  using (id = (select auth.uid()) or public.is_admin());

create policy "profiles_update_self_or_admin" on public.profiles
  for update to authenticated
  using (id = (select auth.uid()) or public.is_admin())
  with check (id = (select auth.uid()) or public.is_admin());
-- 注：role 的变更由 guard_profile_role 触发器限制为「仅管理员」。

create policy "profiles_insert_admin" on public.profiles
  for insert to authenticated
  with check (public.is_admin());
-- 注：常规注册由 handle_new_user 触发器(SECURITY DEFINER)插入，不经过此策略。

create policy "profiles_delete_admin" on public.profiles
  for delete to authenticated
  using (public.is_admin());

-- ============================== cohorts ==============================
create policy "cohorts_select_all_auth" on public.cohorts
  for select to authenticated using (true);
create policy "cohorts_admin_write" on public.cohorts
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- ============================== groups ==============================
-- 所有登录用户可读（补位征集、分配展示都需要）；仅管理员可写。
create policy "groups_select_all_auth" on public.groups
  for select to authenticated using (true);
create policy "groups_admin_write" on public.groups
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- ============================== students ==============================
-- 管理员全权；志愿者只能读自己被分配小组的学员。
create policy "students_select_assigned_or_admin" on public.students
  for select to authenticated
  using (public.is_admin() or public.is_assigned_to_group(group_id));
create policy "students_admin_write" on public.students
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- ============================== assignments ==============================
-- 管理员增删改查；志愿者只能读自己的分配。
create policy "assignments_select_self_or_admin" on public.assignments
  for select to authenticated
  using (public.is_admin() or volunteer_id = (select auth.uid()));
create policy "assignments_admin_write" on public.assignments
  for all to authenticated using (public.is_admin()) with check (public.is_admin());
-- 注：志愿者「认领补位」所需的自助分配将在 Phase 4 用 SECURITY DEFINER 的 RPC 实现。

-- ============================== attendance_records ==============================
-- 志愿者可读写自己被分配小组的记录；删除仅管理员。
create policy "attendance_select_assigned_or_admin" on public.attendance_records
  for select to authenticated
  using (public.is_admin() or public.is_assigned_to_group(group_id));

create policy "attendance_insert_assigned" on public.attendance_records
  for insert to authenticated
  with check (
    public.is_admin()
    or (public.is_assigned_to_group(group_id) and volunteer_id = (select auth.uid()))
  );

create policy "attendance_update_assigned" on public.attendance_records
  for update to authenticated
  using (public.is_admin() or public.is_assigned_to_group(group_id))
  with check (
    public.is_admin()
    or (public.is_assigned_to_group(group_id) and volunteer_id = (select auth.uid()))
  );

create policy "attendance_delete_admin" on public.attendance_records
  for delete to authenticated using (public.is_admin());

-- ============================== availability ==============================
-- 志愿者只能读写自己的；管理员可查看全部（汇总）。
create policy "availability_select_self_or_admin" on public.availability
  for select to authenticated
  using (public.is_admin() or volunteer_id = (select auth.uid()));

create policy "availability_insert_self" on public.availability
  for insert to authenticated
  with check (volunteer_id = (select auth.uid()));

create policy "availability_update_self" on public.availability
  for update to authenticated
  using (volunteer_id = (select auth.uid()))
  with check (volunteer_id = (select auth.uid()));

create policy "availability_admin_write" on public.availability
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- ============================== coverage_requests ==============================
-- 志愿者可读 open（或自己认领过）的请求；可把 open 改为 covered 并认领。管理员全权。
create policy "coverage_select_open_or_own_or_admin" on public.coverage_requests
  for select to authenticated
  using (
    public.is_admin()
    or status = 'open'
    or covered_by = (select auth.uid())
  );

create policy "coverage_update_claim" on public.coverage_requests
  for update to authenticated
  using (public.is_admin() or status = 'open')
  with check (
    public.is_admin()
    or (status = 'covered' and covered_by = (select auth.uid()))
  );

create policy "coverage_admin_write" on public.coverage_requests
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- ============================== notifications ==============================
-- 仅本人可读/改/删自己的通知（符合「只能被本人读取」，管理员也不例外）。
create policy "notifications_select_own" on public.notifications
  for select to authenticated
  using (recipient_id = (select auth.uid()));

create policy "notifications_update_own" on public.notifications
  for update to authenticated
  using (recipient_id = (select auth.uid()))
  with check (recipient_id = (select auth.uid()));

create policy "notifications_delete_own" on public.notifications
  for delete to authenticated
  using (recipient_id = (select auth.uid()));

create policy "notifications_insert_admin" on public.notifications
  for insert to authenticated
  with check (public.is_admin());
-- 注：Edge Function 以 service_role 运行，绕过 RLS 批量写入通知（Phase 4）。


-- ===== 20260618093000_classes_and_contribution.sql =====
-- 迁移：4 个真实班级 + 各自的小组；评估改为单一 Contribution(0-3)
-- 说明：沿用 cohorts 表作为「班级(class)」层级；前端 UI 以 "Class" 呈现。
-- 本迁移可在已部署的库上安全运行一次。

-- 1) 移除初期的测试期次（级联删除 Group A/B/C 及其学员/出勤/分配）
delete from public.cohorts where id = '00000000-0000-0000-0000-0000000000c1';

-- 2) attendance_records：评估从「出席/视频/贡献」三个布尔，改为单一 contribution 分数
--    (0-3，可空 = 未评估)
alter table public.attendance_records
  drop column if exists attended,
  drop column if exists video_on,
  drop column if exists contributed,
  add column if not exists contribution smallint check (contribution >= 0 and contribution <= 3);

-- 3) groups 增加 (cohort_id, name) 唯一约束（防重名 + 支持幂等导入）
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'groups_cohort_name_unique') then
    alter table public.groups add constraint groups_cohort_name_unique unique (cohort_id, name);
  end if;
end $$;

-- 4) 四个班级
insert into public.cohorts (id, name, is_active) values
  ('00000000-0000-0000-0000-0000000060a0', 'MMin 6P Monday Morning',  true),
  ('00000000-0000-0000-0000-0000000060b0', 'MMin 6L Tuesday Night',   true),
  ('00000000-0000-0000-0000-0000000070a0', 'MMin 7P Tuesday Morning', true),
  ('00000000-0000-0000-0000-0000000070b0', 'MMin 7L Monday Night',    true)
on conflict (id) do nothing;

-- 5) 各班级的小组 Group 1..N（共 28+43+21+64 = 156 个）
insert into public.groups (cohort_id, name, meeting_day)
select c.cid, 'Group ' || g, c.day
from (values
  ('00000000-0000-0000-0000-0000000060a0'::uuid, 28, 'Monday'),
  ('00000000-0000-0000-0000-0000000060b0'::uuid, 43, 'Tuesday'),
  ('00000000-0000-0000-0000-0000000070a0'::uuid, 21, 'Tuesday'),
  ('00000000-0000-0000-0000-0000000070b0'::uuid, 64, 'Monday')
) as c(cid, n, day)
cross join lateral generate_series(1, c.n) as g
on conflict (cohort_id, name) do nothing;


-- ===== 20260618100000_phase4_scheduling.sql =====
-- Phase 4：每周可用性提醒 + 补位调度（数据库层）
-- 站内通知/可用性/补位全部用 SQL 函数实现，由 pg_cron 定时调用（见 pg_cron_setup.sql）。
-- 短信由可选的 Edge Function 处理（见 supabase/functions/）。

-- ============================== 应用设置（单行）==============================
create table if not exists public.app_settings (
  id                boolean primary key default true,
  reminders_enabled boolean not null default true,
  term_break_start  date,
  term_break_end    date,
  updated_at        timestamptz not null default now(),
  constraint app_settings_singleton check (id)
);
insert into public.app_settings (id) values (true) on conflict (id) do nothing;

alter table public.app_settings enable row level security;

create policy "app_settings_read_auth" on public.app_settings
  for select to authenticated using (true);
create policy "app_settings_admin_write" on public.app_settings
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- ============================== 辅助：下周一日期 ==============================
create or replace function public.next_week_monday()
returns date
language sql
stable
set search_path = ''
as $$
  select (date_trunc('week', now()) + interval '7 days')::date;
$$;

-- ============================== 每周可用性检查 ==============================
-- 为每位志愿者创建下周 availability(null) + weekly_check 站内通知。
-- 跳过 term break；可被 pg_cron(无 auth 上下文) 或管理员手动调用。
create or replace function public.run_weekly_availability_check()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  wk date := public.next_week_monday();
  s  public.app_settings;
  n  integer := 0;
begin
  -- 手动触发限管理员；cron（auth.uid() 为 null）放行
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  select * into s from public.app_settings where id;
  if s.reminders_enabled is distinct from true then
    return 0;
  end if;
  -- 下周落在 term break 内 → 不提醒
  if s.term_break_start is not null and s.term_break_end is not null
     and wk between s.term_break_start and s.term_break_end then
    return 0;
  end if;

  insert into public.availability (volunteer_id, week_start_date, is_available)
  select p.id, wk, null
  from public.profiles p
  where p.role = 'volunteer'
  on conflict (volunteer_id, week_start_date) do nothing;

  insert into public.notifications (recipient_id, type, title, body)
  select p.id, 'weekly_check', 'Are you available next week?',
         'Please confirm whether you can supervise during the week of '
           || to_char(wk, 'YYYY-MM-DD') || '.'
  from public.profiles p
  where p.role = 'volunteer';

  get diagnostics n = row_count;
  return n;
end;
$$;

-- ============================== 汇总缺人 + 补位征集 ==============================
-- 找出下周不可用志愿者负责的小组 → 建 open 补位请求 → 给全体志愿者推通知。
create or replace function public.run_summarize_coverage()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  wk date := public.next_week_monday();
  n  integer := 0;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  insert into public.coverage_requests (group_id, week_start_date, reason, status)
  select distinct a.group_id, wk, 'Assigned volunteer unavailable', 'open'
  from public.availability av
  join public.assignments a on a.volunteer_id = av.volunteer_id
  where av.week_start_date = wk and av.is_available = false
  on conflict (group_id, week_start_date) do nothing;

  if exists (
    select 1 from public.coverage_requests
    where week_start_date = wk and status = 'open'
  ) then
    insert into public.notifications (recipient_id, type, title, body)
    select p.id, 'coverage_request', 'Coverage needed',
           'Some groups need coverage for the week of '
             || to_char(wk, 'YYYY-MM-DD') || '. Can you help?'
    from public.profiles p
    where p.role = 'volunteer';
  end if;

  select count(*) into n
  from public.coverage_requests
  where week_start_date = wk and status = 'open';
  return n;
end;
$$;

-- ============================== 志愿者认领补位 ==============================
-- 原子操作：open → covered（记录认领人）+ 建立临时分配。
create or replace function public.claim_coverage(p_request_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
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

  update public.coverage_requests
    set status = 'covered', covered_by = uid
    where id = p_request_id;

  insert into public.assignments (group_id, volunteer_id)
    values (req.group_id, uid)
    on conflict (group_id, volunteer_id) do nothing;
end;
$$;

-- ============================== 授权 ==============================
-- 内部已做角色校验：手动触发限管理员、认领需登录。
grant execute on function public.run_weekly_availability_check() to authenticated;
grant execute on function public.run_summarize_coverage() to authenticated;
grant execute on function public.claim_coverage(uuid) to authenticated;


-- ===== 20260618110000_email_reminders.sql =====
-- Phase 4：Email 提醒（pg_net + Resend，无需 Edge Function/CLI）
-- 站内通知不变；这里增加「发邮件」能力。
-- Resend 的 API key / 发件人 / App URL 存放在 Supabase Vault（见 email_setup.sql）。

-- pg_net（本地无此扩展时忽略，便于 Docker 校验函数逻辑）
do $$ begin
  execute 'create extension if not exists pg_net';
exception when others then
  raise notice 'pg_net not available here (ok for local test): %', sqlerrm;
end $$;

-- 通用发信：从 Vault 读 Resend 配置；未配置则跳过（不报错，站内通知照常）。
-- 不授予普通用户执行权限——仅供下面的 SECURITY DEFINER 函数内部调用。
create or replace function public.app_send_email(p_to text, p_subject text, p_html text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  api_key    text;
  from_email text;
begin
  select decrypted_secret into api_key    from vault.decrypted_secrets where name = 'resend_api_key';
  select decrypted_secret into from_email from vault.decrypted_secrets where name = 'resend_from_email';
  if api_key is null or from_email is null or p_to is null then
    return; -- 未配置 Resend → 跳过发信
  end if;
  perform net.http_post(
    url     := 'https://api.resend.com/emails',
    headers := jsonb_build_object('Authorization', 'Bearer ' || api_key, 'Content-Type', 'application/json'),
    body    := jsonb_build_object('from', from_email, 'to', p_to, 'subject', p_subject, 'html', p_html)
  );
end;
$$;

-- ---------- 重建 run_weekly_availability_check：新增 p_send_email ----------
-- 默认 false：管理员手动「Run now」只建站内通知、不发邮件；cron 传 true 才发邮件。
drop function if exists public.run_weekly_availability_check();
create or replace function public.run_weekly_availability_check(p_send_email boolean default false)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  wk      date := public.next_week_monday();
  s       public.app_settings;
  n       integer := 0;
  app_url text;
  r       record;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  select * into s from public.app_settings where id;
  if s.reminders_enabled is distinct from true then return 0; end if;
  if s.term_break_start is not null and s.term_break_end is not null
     and wk between s.term_break_start and s.term_break_end then
    return 0;
  end if;

  insert into public.availability (volunteer_id, week_start_date, is_available)
  select p.id, wk, null from public.profiles p where p.role = 'volunteer'
  on conflict (volunteer_id, week_start_date) do nothing;

  insert into public.notifications (recipient_id, type, title, body)
  select p.id, 'weekly_check', 'Are you available next week?',
         'Please confirm whether you can supervise during the week of ' || to_char(wk, 'YYYY-MM-DD') || '.'
  from public.profiles p where p.role = 'volunteer';
  get diagnostics n = row_count;

  if p_send_email then
    select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
    for r in
      select u.email, p.full_name from public.profiles p
      join auth.users u on u.id = p.id
      where p.role = 'volunteer' and u.email is not null
    loop
      perform public.app_send_email(
        r.email,
        'APIIS — Are you available next week?',
        '<p>Hi ' || coalesce(r.full_name, '') || ',</p>'
          || '<p>Please confirm whether you can supervise during the week of <b>'
          || to_char(wk, 'YYYY-MM-DD') || '</b>.</p>'
          || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer</a></p>' else '' end
      );
    end loop;
  end if;

  return n;
end;
$$;

-- ---------- 重建 run_summarize_coverage：新增 p_send_email ----------
drop function if exists public.run_summarize_coverage();
create or replace function public.run_summarize_coverage(p_send_email boolean default false)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  wk       date := public.next_week_monday();
  n        integer := 0;
  app_url  text;
  r        record;
  has_open boolean;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  insert into public.coverage_requests (group_id, week_start_date, reason, status)
  select distinct a.group_id, wk, 'Assigned volunteer unavailable', 'open'
  from public.availability av
  join public.assignments a on a.volunteer_id = av.volunteer_id
  where av.week_start_date = wk and av.is_available = false
  on conflict (group_id, week_start_date) do nothing;

  select exists (
    select 1 from public.coverage_requests where week_start_date = wk and status = 'open'
  ) into has_open;

  if has_open then
    insert into public.notifications (recipient_id, type, title, body)
    select p.id, 'coverage_request', 'Coverage needed',
           'Some groups need coverage for the week of ' || to_char(wk, 'YYYY-MM-DD') || '. Can you help?'
    from public.profiles p where p.role = 'volunteer';

    if p_send_email then
      select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
      for r in
        select u.email, p.full_name from public.profiles p
        join auth.users u on u.id = p.id
        where p.role = 'volunteer' and u.email is not null
      loop
        perform public.app_send_email(
          r.email,
          'APIIS — Coverage needed',
          '<p>Hi ' || coalesce(r.full_name, '') || ',</p>'
            || '<p>Some groups need coverage for the week of <b>'
            || to_char(wk, 'YYYY-MM-DD') || '</b>. Can you help?</p>'
            || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer</a></p>' else '' end
        );
      end loop;
    end if;
  end if;

  select count(*) into n from public.coverage_requests where week_start_date = wk and status = 'open';
  return n;
end;
$$;

grant execute on function public.run_weekly_availability_check(boolean) to authenticated;
grant execute on function public.run_summarize_coverage(boolean) to authenticated;


-- ===== 20260618120000_volunteer_activity.sql =====
-- Phase 5+：志愿者出席/活跃度报表（只读聚合，管理员专用）
-- 不新增录入数据：出席从「该志愿者填过的出勤记录」推导；补位从 coverage_requests.covered_by。

create or replace function public.admin_volunteer_activity()
returns table (
  volunteer_id      uuid,
  full_name         text,
  assigned_groups   bigint,
  sessions_recorded bigint, -- 推导出席：填过出勤的不同 (小组, 上课日) 数
  last_active       date,   -- 最近一次填出勤的日期
  coverage_count    bigint  -- 帮别人补位的次数
)
language sql
security definer
set search_path = ''
as $$
  select
    p.id,
    p.full_name,
    (select count(*) from public.assignments a where a.volunteer_id = p.id),
    (select count(distinct (ar.group_id, ar.session_date))
       from public.attendance_records ar where ar.volunteer_id = p.id),
    (select max(ar.session_date)
       from public.attendance_records ar where ar.volunteer_id = p.id),
    (select count(*) from public.coverage_requests cr where cr.covered_by = p.id)
  from public.profiles p
  where p.role = 'volunteer'
    and public.is_admin()   -- 非管理员调用返回空集
  order by p.full_name;
$$;

grant execute on function public.admin_volunteer_activity() to authenticated;


-- ===== 20260618130000_admin_create_volunteer.sql =====
-- Phase 5+：管理员创建志愿者账号（供 App 内「导入志愿者」调用）
-- SECURITY DEFINER + is_admin 守门；沿用 seed 的 auth.users + identities 建号方式。
-- search_path 含 extensions：crypt/gen_salt 在 Supabase(extensions) 与本地(public) 都能解析。

create or replace function public.admin_create_volunteer(
  p_email     text,
  p_full_name text,
  p_phone     text,
  p_password  text
)
returns uuid
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  uid uuid;
begin
  if not public.is_admin() then
    raise exception 'Admins only';
  end if;
  if p_email is null or btrim(p_email) = '' or p_password is null or p_password = '' then
    raise exception 'email and password are required';
  end if;
  if exists (select 1 from auth.users where lower(email) = lower(btrim(p_email))) then
    raise exception 'A user with email % already exists', p_email;
  end if;

  uid := gen_random_uuid();

  insert into auth.users (
    instance_id, id, aud, role, email, encrypted_password,
    email_confirmed_at, created_at, updated_at,
    raw_app_meta_data, raw_user_meta_data, is_super_admin,
    confirmation_token, recovery_token, email_change_token_new, email_change
  ) values (
    '00000000-0000-0000-0000-000000000000', uid, 'authenticated', 'authenticated',
    lower(btrim(p_email)), crypt(p_password, gen_salt('bf')),
    now(), now(), now(),
    '{"provider":"email","providers":["email"]}',
    jsonb_build_object('full_name', coalesce(p_full_name, ''), 'role', 'volunteer', 'phone', p_phone),
    false, '', '', '', ''
  );

  insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (
    gen_random_uuid(), uid, uid::text,
    jsonb_build_object('sub', uid::text, 'email', lower(btrim(p_email))),
    'email', now(), now(), now()
  );

  -- 触发器通常已建 profile；这里 upsert 确保姓名/电话/角色正确
  insert into public.profiles (id, full_name, role, phone)
  values (uid, coalesce(p_full_name, ''), 'volunteer', p_phone)
  on conflict (id) do update
    set full_name = excluded.full_name, role = 'volunteer', phone = excluded.phone;

  return uid;
end;
$$;

grant execute on function public.admin_create_volunteer(text, text, text, text) to authenticated;


-- ===== 20260618140000_student_email_unique.sql =====
-- 学生以 email 为唯一基准（姓名可能重名）。
-- 允许多个 NULL（历史/无邮箱数据），非空 email 唯一。
-- 注意：若已有重复的非空 email，加约束会失败 —— 需先人工去重再跑本迁移。

-- 统一小写，避免大小写造成的“假重复”
update public.students set email = lower(email)
 where email is not null and email <> lower(email);

do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'students_email_unique') then
    alter table public.students add constraint students_email_unique unique (email);
  end if;
end $$;


-- ===== 20260618150000_volunteer_import_and_delete.sql =====
-- 志愿者：导入(可带小组分配，幂等) + 删除

-- 取代旧的 admin_create_volunteer
drop function if exists public.admin_create_volunteer(text, text, text, text);

-- 幂等导入：邮箱不存在则建号；已存在则复用并更新姓名/电话；可选地分配到某小组。
create or replace function public.admin_import_volunteer(
  p_email     text,
  p_full_name text,
  p_phone     text,
  p_password  text,
  p_group_id  uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  uid uuid;
begin
  if not public.is_admin() then
    raise exception 'Admins only';
  end if;
  if p_email is null or btrim(p_email) = '' then
    raise exception 'email is required';
  end if;

  select id into uid from auth.users where lower(email) = lower(btrim(p_email));

  if uid is null then
    if p_password is null or p_password = '' then
      raise exception 'password is required for a new volunteer';
    end if;
    uid := gen_random_uuid();
    insert into auth.users (
      instance_id, id, aud, role, email, encrypted_password,
      email_confirmed_at, created_at, updated_at,
      raw_app_meta_data, raw_user_meta_data, is_super_admin,
      confirmation_token, recovery_token, email_change_token_new, email_change
    ) values (
      '00000000-0000-0000-0000-000000000000', uid, 'authenticated', 'authenticated',
      lower(btrim(p_email)), crypt(p_password, gen_salt('bf')),
      now(), now(), now(),
      '{"provider":"email","providers":["email"]}',
      jsonb_build_object('full_name', coalesce(p_full_name, ''), 'role', 'volunteer', 'phone', p_phone),
      false, '', '', '', ''
    );
    insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
    values (gen_random_uuid(), uid, uid::text,
            jsonb_build_object('sub', uid::text, 'email', lower(btrim(p_email))), 'email', now(), now(), now());
  end if;

  insert into public.profiles (id, full_name, role, phone)
  values (uid, coalesce(p_full_name, ''), 'volunteer', p_phone)
  on conflict (id) do update
    set full_name = excluded.full_name, role = 'volunteer', phone = excluded.phone;

  if p_group_id is not null then
    insert into public.assignments (group_id, volunteer_id)
    values (p_group_id, uid)
    on conflict (group_id, volunteer_id) do nothing;
  end if;

  return uid;
end;
$$;

-- 删除志愿者：删 auth.users → 级联删 profile/assignments/availability/notifications；
-- attendance/coverage 的引用置空。仅限删志愿者（不可删管理员）。
create or replace function public.admin_delete_volunteer(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
begin
  if not public.is_admin() then
    raise exception 'Admins only';
  end if;
  if not exists (select 1 from public.profiles where id = p_id and role = 'volunteer') then
    raise exception 'Not a volunteer';
  end if;
  delete from auth.users where id = p_id;
end;
$$;

grant execute on function public.admin_import_volunteer(text, text, text, text, uuid) to authenticated;
grant execute on function public.admin_delete_volunteer(uuid) to authenticated;


-- ===== 20260618160000_role_management.sql =====
-- 角色管理：放宽 guard_profile_role —— 仅拦截「已登录的非管理员」改 role。
-- 无 auth 上下文（SQL Editor / service_role / cron 等可信场景）允许改 role，
-- 以便用 SQL 给首个/超级管理员 bootstrap，且不影响 App 内的安全（登录的志愿者仍被拦）。

create or replace function public.guard_profile_role()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if (new.role is distinct from old.role)
     and (select auth.uid()) is not null
     and not public.is_admin() then
    raise exception '只有管理员可以修改角色 (role)';
  end if;
  return new;
end;
$$;


-- ===== 20260618170000_user_management.sql =====
-- 用户管理：列表返回全部用户(志愿者+管理员)并带 role；删除可针对任意非自己用户。
-- 这样提升为管理员后仍可在列表里管理（降级/删除）。

-- 活跃度/列表：返回所有用户 + role（之前只返回 volunteer）
-- 返回类型变了，需先 drop 再建。
drop function if exists public.admin_volunteer_activity();
create or replace function public.admin_volunteer_activity()
returns table (
  volunteer_id      uuid,
  full_name         text,
  role              text,
  assigned_groups   bigint,
  sessions_recorded bigint,
  last_active       date,
  coverage_count    bigint
)
language sql
security definer
set search_path = ''
as $$
  select
    p.id,
    p.full_name,
    p.role,
    (select count(*) from public.assignments a where a.volunteer_id = p.id),
    (select count(distinct (ar.group_id, ar.session_date))
       from public.attendance_records ar where ar.volunteer_id = p.id),
    (select max(ar.session_date)
       from public.attendance_records ar where ar.volunteer_id = p.id),
    (select count(*) from public.coverage_requests cr where cr.covered_by = p.id)
  from public.profiles p
  where public.is_admin()
  order by p.full_name;
$$;

-- 删除用户：可删任意用户，但不能删自己（防止自锁）。
create or replace function public.admin_delete_volunteer(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
begin
  if not public.is_admin() then
    raise exception 'Admins only';
  end if;
  if p_id = (select auth.uid()) then
    raise exception 'You cannot delete your own account';
  end if;
  if not exists (select 1 from public.profiles where id = p_id) then
    raise exception 'User not found';
  end if;
  delete from auth.users where id = p_id;
end;
$$;

grant execute on function public.admin_volunteer_activity() to authenticated;
grant execute on function public.admin_delete_volunteer(uuid) to authenticated;


-- ===== 20260619090000_super_admin.sql =====
-- 三级角色：super_admin > admin > volunteer
--   super_admin：可任命/撤销 admin、删 admin 与 volunteer；不可被他人删/降级。
--   admin：日常管理 + 只能删 volunteer；不能改任何人角色、不能删 admin/super_admin。
-- is_admin() 同时认 admin 与 super_admin（现有 RLS/权限无需改动）。
-- 取代之前的 protected 方案。

-- 1) 先移除依赖 protected 的旧列表函数，再删列
drop function if exists public.admin_volunteer_activity();
alter table public.profiles drop column if exists protected;

-- 2) 角色取值放开到三种
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles
  add constraint profiles_role_check check (role in ('super_admin', 'admin', 'volunteer'));

-- 3) is_admin 同时认 admin / super_admin
create or replace function public.is_admin()
returns boolean language sql security definer stable set search_path = '' as $$
  select exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role in ('admin', 'super_admin')
  );
$$;

-- 4) is_super_admin
create or replace function public.is_super_admin()
returns boolean language sql security definer stable set search_path = '' as $$
  select exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role = 'super_admin'
  );
$$;
grant execute on function public.is_super_admin() to anon, authenticated;

-- 5) 角色守卫：仅 super_admin（或无 auth 的可信上下文）可改角色
create or replace function public.guard_profile_role()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if (new.role is distinct from old.role)
     and (select auth.uid()) is not null
     and not public.is_super_admin() then
    raise exception '只有超级管理员可以修改角色 (role)';
  end if;
  return new;
end;
$$;

-- 6) 删除：admin 只能删 volunteer；super_admin 可删 admin/volunteer；任何人不可删 super_admin / 自己
create or replace function public.admin_delete_volunteer(p_id uuid)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare
  target_role text;
begin
  if not public.is_admin() then
    raise exception 'Admins only';
  end if;
  if p_id = (select auth.uid()) then
    raise exception 'You cannot delete your own account';
  end if;
  select role into target_role from public.profiles where id = p_id;
  if target_role is null then
    raise exception 'User not found';
  end if;
  if target_role = 'super_admin' then
    raise exception 'A super admin cannot be deleted here';
  end if;
  if target_role = 'admin' and not public.is_super_admin() then
    raise exception 'Only a super admin can delete an admin';
  end if;
  delete from auth.users where id = p_id;
end;
$$;

-- 7) 重建列表函数（返回 role；不再有 protected）
create or replace function public.admin_volunteer_activity()
returns table (
  volunteer_id      uuid,
  full_name         text,
  role              text,
  assigned_groups   bigint,
  sessions_recorded bigint,
  last_active       date,
  coverage_count    bigint
)
language sql security definer set search_path = '' as $$
  select
    p.id, p.full_name, p.role,
    (select count(*) from public.assignments a where a.volunteer_id = p.id),
    (select count(distinct (ar.group_id, ar.session_date))
       from public.attendance_records ar where ar.volunteer_id = p.id),
    (select max(ar.session_date) from public.attendance_records ar where ar.volunteer_id = p.id),
    (select count(*) from public.coverage_requests cr where cr.covered_by = p.id)
  from public.profiles p
  where public.is_admin()
  order by p.full_name;
$$;
grant execute on function public.admin_volunteer_activity() to authenticated;

-- 8) 把 itsupport@apiis.org 设为 super_admin
update public.profiles p set role = 'super_admin'
from auth.users u
where u.id = p.id and lower(u.email) = 'itsupport@apiis.org';

-- ── 20260619100000_volunteer_email：志愿者列表增加 email 列（join auth.users） ──
drop function if exists public.admin_volunteer_activity();
create or replace function public.admin_volunteer_activity()
returns table (
  volunteer_id      uuid,
  full_name         text,
  email             text,
  role              text,
  assigned_groups   bigint,
  sessions_recorded bigint,
  last_active       date,
  coverage_count    bigint
)
language sql security definer set search_path = '' as $$
  select
    p.id, p.full_name, u.email::text, p.role,
    (select count(*) from public.assignments a where a.volunteer_id = p.id),
    (select count(distinct (ar.group_id, ar.session_date))
       from public.attendance_records ar where ar.volunteer_id = p.id),
    (select max(ar.session_date) from public.attendance_records ar where ar.volunteer_id = p.id),
    (select count(*) from public.coverage_requests cr where cr.covered_by = p.id)
  from public.profiles p
  join auth.users u on u.id = p.id
  where public.is_admin()
  order by p.full_name;
$$;
grant execute on function public.admin_volunteer_activity() to authenticated;




-- ===== 20260619110000_calendar_sessions：课程日历 + 提醒按日历跳过 break =====
-- 课程日历（按 Excel 排课表）：每套课程 0~66 周的上课日期。
-- 提醒系统据此判断「下周一是否真实上课日」，自动跳过所有 term break。

create table if not exists public.class_sessions (
  curriculum   text not null,
  week         int  not null,
  session_date date not null,
  primary key (curriculum, week),
  unique (curriculum, session_date)
);
create index if not exists class_sessions_date_idx on public.class_sessions (session_date);

alter table public.class_sessions enable row level security;
drop policy if exists "class_sessions_read_auth" on public.class_sessions;
create policy "class_sessions_read_auth" on public.class_sessions
  for select to authenticated using (true);
drop policy if exists "class_sessions_admin_write" on public.class_sessions;
create policy "class_sessions_admin_write" on public.class_sessions
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

insert into public.class_sessions (curriculum, week, session_date) values
  ('MMin 6', 0, '2025-02-03'),
  ('MMin 6', 1, '2025-02-10'),
  ('MMin 6', 2, '2025-02-17'),
  ('MMin 6', 3, '2025-02-24'),
  ('MMin 6', 4, '2025-03-03'),
  ('MMin 6', 5, '2025-03-10'),
  ('MMin 6', 6, '2025-03-17'),
  ('MMin 6', 7, '2025-03-24'),
  ('MMin 6', 8, '2025-04-07'),
  ('MMin 6', 9, '2025-04-14'),
  ('MMin 6', 10, '2025-04-21'),
  ('MMin 6', 11, '2025-04-28'),
  ('MMin 6', 12, '2025-05-05'),
  ('MMin 6', 13, '2025-05-12'),
  ('MMin 6', 14, '2025-05-19'),
  ('MMin 6', 15, '2025-05-26'),
  ('MMin 6', 16, '2025-06-02'),
  ('MMin 6', 17, '2025-06-09'),
  ('MMin 6', 18, '2025-06-30'),
  ('MMin 6', 19, '2025-07-07'),
  ('MMin 6', 20, '2025-07-14'),
  ('MMin 6', 21, '2025-07-21'),
  ('MMin 6', 22, '2025-07-28'),
  ('MMin 6', 23, '2025-08-04'),
  ('MMin 6', 24, '2025-08-11'),
  ('MMin 6', 25, '2025-08-18'),
  ('MMin 6', 26, '2025-08-25'),
  ('MMin 6', 27, '2025-09-01'),
  ('MMin 6', 28, '2025-09-22'),
  ('MMin 6', 29, '2025-09-29'),
  ('MMin 6', 30, '2025-10-06'),
  ('MMin 6', 31, '2025-10-13'),
  ('MMin 6', 32, '2025-10-20'),
  ('MMin 6', 33, '2025-10-27'),
  ('MMin 6', 34, '2025-11-03'),
  ('MMin 6', 35, '2026-02-09'),
  ('MMin 6', 36, '2026-02-16'),
  ('MMin 6', 37, '2026-02-23'),
  ('MMin 6', 38, '2026-03-02'),
  ('MMin 6', 39, '2026-03-09'),
  ('MMin 6', 40, '2026-03-16'),
  ('MMin 6', 41, '2026-03-23'),
  ('MMin 6', 42, '2026-04-13'),
  ('MMin 6', 43, '2026-04-20'),
  ('MMin 6', 44, '2026-04-27'),
  ('MMin 6', 45, '2026-05-04'),
  ('MMin 6', 46, '2026-05-11'),
  ('MMin 6', 47, '2026-05-18'),
  ('MMin 6', 48, '2026-05-25'),
  ('MMin 6', 49, '2026-06-01'),
  ('MMin 6', 50, '2026-06-08'),
  ('MMin 6', 51, '2026-06-29'),
  ('MMin 6', 52, '2026-07-06'),
  ('MMin 6', 53, '2026-07-13'),
  ('MMin 6', 54, '2026-07-20'),
  ('MMin 6', 55, '2026-07-27'),
  ('MMin 6', 56, '2026-08-03'),
  ('MMin 6', 57, '2026-08-10'),
  ('MMin 6', 58, '2026-08-17'),
  ('MMin 6', 59, '2026-08-24'),
  ('MMin 6', 60, '2026-09-14'),
  ('MMin 6', 61, '2026-09-21'),
  ('MMin 6', 62, '2026-09-28'),
  ('MMin 6', 63, '2026-10-05'),
  ('MMin 6', 64, '2026-10-12'),
  ('MMin 6', 65, '2026-10-19'),
  ('MMin 6', 66, '2026-10-26'),
  ('MMin 7', 0, '2026-02-02'),
  ('MMin 7', 1, '2026-02-09'),
  ('MMin 7', 2, '2026-02-16'),
  ('MMin 7', 3, '2026-02-23'),
  ('MMin 7', 4, '2026-03-02'),
  ('MMin 7', 5, '2026-03-09'),
  ('MMin 7', 6, '2026-03-16'),
  ('MMin 7', 7, '2026-03-23'),
  ('MMin 7', 8, '2026-04-13'),
  ('MMin 7', 9, '2026-04-20'),
  ('MMin 7', 10, '2026-04-27'),
  ('MMin 7', 11, '2026-05-04'),
  ('MMin 7', 12, '2026-05-11'),
  ('MMin 7', 13, '2026-05-18'),
  ('MMin 7', 14, '2026-05-25'),
  ('MMin 7', 15, '2026-06-01'),
  ('MMin 7', 16, '2026-06-08'),
  ('MMin 7', 17, '2026-06-29'),
  ('MMin 7', 18, '2026-07-06'),
  ('MMin 7', 19, '2026-07-13'),
  ('MMin 7', 20, '2026-07-20'),
  ('MMin 7', 21, '2026-07-27'),
  ('MMin 7', 22, '2026-08-03'),
  ('MMin 7', 23, '2026-08-10'),
  ('MMin 7', 24, '2026-08-17'),
  ('MMin 7', 25, '2026-08-24'),
  ('MMin 7', 26, '2026-09-14'),
  ('MMin 7', 27, '2026-09-21'),
  ('MMin 7', 28, '2026-09-28'),
  ('MMin 7', 29, '2026-10-05'),
  ('MMin 7', 30, '2026-10-12'),
  ('MMin 7', 31, '2026-10-19'),
  ('MMin 7', 32, '2026-10-26'),
  ('MMin 7', 33, '2027-02-08'),
  ('MMin 7', 34, '2027-02-15'),
  ('MMin 7', 35, '2027-02-22'),
  ('MMin 7', 36, '2027-03-01'),
  ('MMin 7', 37, '2027-03-08'),
  ('MMin 7', 38, '2027-03-15'),
  ('MMin 7', 39, '2027-03-22'),
  ('MMin 7', 40, '2027-03-29'),
  ('MMin 7', 41, '2027-04-12'),
  ('MMin 7', 42, '2027-04-19'),
  ('MMin 7', 43, '2027-04-26'),
  ('MMin 7', 44, '2027-05-03'),
  ('MMin 7', 45, '2027-05-10'),
  ('MMin 7', 46, '2027-05-17'),
  ('MMin 7', 47, '2027-05-24'),
  ('MMin 7', 48, '2027-05-31'),
  ('MMin 7', 49, '2027-06-07'),
  ('MMin 7', 50, '2027-06-21'),
  ('MMin 7', 51, '2027-06-28'),
  ('MMin 7', 52, '2027-07-05'),
  ('MMin 7', 53, '2027-07-12'),
  ('MMin 7', 54, '2027-07-19'),
  ('MMin 7', 55, '2027-07-26'),
  ('MMin 7', 56, '2027-08-02'),
  ('MMin 7', 57, '2027-08-09'),
  ('MMin 7', 58, '2027-08-16'),
  ('MMin 7', 59, '2027-08-23'),
  ('MMin 7', 60, '2027-08-30'),
  ('MMin 7', 61, '2027-09-06'),
  ('MMin 7', 62, '2027-09-20'),
  ('MMin 7', 63, '2027-09-27'),
  ('MMin 7', 64, '2027-10-04'),
  ('MMin 7', 65, '2027-10-11'),
  ('MMin 7', 66, '2027-10-18')
on conflict (curriculum, week) do update set session_date = excluded.session_date;

-- ---------- 提醒函数：用「下周一是否上课日」取代单一 term_break 判断 ----------
drop function if exists public.run_weekly_availability_check(boolean);
create or replace function public.run_weekly_availability_check(p_send_email boolean default false)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk      date := public.next_week_monday();
  s       public.app_settings;
  n       integer := 0;
  app_url text;
  r       record;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  select * into s from public.app_settings where id;
  if s.reminders_enabled is distinct from true then return 0; end if;
  -- 下周一不是任何课程的真实上课日 → 跳过（自动覆盖所有 break）
  if not exists (select 1 from public.class_sessions where session_date = wk) then
    return 0;
  end if;

  insert into public.availability (volunteer_id, week_start_date, is_available)
  select p.id, wk, null from public.profiles p where p.role = 'volunteer'
  on conflict (volunteer_id, week_start_date) do nothing;

  insert into public.notifications (recipient_id, type, title, body)
  select p.id, 'weekly_check', 'Are you available next week?',
         'Please confirm whether you can supervise during the week of ' || to_char(wk, 'YYYY-MM-DD') || '.'
  from public.profiles p where p.role = 'volunteer';
  get diagnostics n = row_count;

  if p_send_email then
    select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
    for r in
      select u.email, p.full_name from public.profiles p
      join auth.users u on u.id = p.id
      where p.role = 'volunteer' and u.email is not null
    loop
      perform public.app_send_email(
        r.email,
        'APIIS — Are you available next week?',
        '<p>Hi ' || coalesce(r.full_name, '') || ',</p>'
          || '<p>Please confirm whether you can supervise during the week of <b>'
          || to_char(wk, 'YYYY-MM-DD') || '</b>.</p>'
          || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer</a></p>' else '' end
      );
    end loop;
  end if;

  return n;
end;
$$;

drop function if exists public.run_summarize_coverage(boolean);
create or replace function public.run_summarize_coverage(p_send_email boolean default false)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk       date := public.next_week_monday();
  n        integer := 0;
  app_url  text;
  r        record;
  has_open boolean;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  -- 下周一不是上课日 → 不生成补位请求
  if not exists (select 1 from public.class_sessions where session_date = wk) then
    return 0;
  end if;

  insert into public.coverage_requests (group_id, week_start_date, reason, status)
  select distinct a.group_id, wk, 'Assigned volunteer unavailable', 'open'
  from public.availability av
  join public.assignments a on a.volunteer_id = av.volunteer_id
  where av.week_start_date = wk and av.is_available = false
  on conflict (group_id, week_start_date) do nothing;

  select exists (
    select 1 from public.coverage_requests where week_start_date = wk and status = 'open'
  ) into has_open;

  if has_open then
    insert into public.notifications (recipient_id, type, title, body)
    select p.id, 'coverage_request', 'Coverage needed',
           'Some groups need coverage for the week of ' || to_char(wk, 'YYYY-MM-DD') || '. Can you help?'
    from public.profiles p where p.role = 'volunteer';

    if p_send_email then
      select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
      for r in
        select u.email, p.full_name from public.profiles p
        join auth.users u on u.id = p.id
        where p.role = 'volunteer' and u.email is not null
      loop
        perform public.app_send_email(
          r.email,
          'APIIS — Coverage needed',
          '<p>Hi ' || coalesce(r.full_name, '') || ',</p>'
            || '<p>Some groups need coverage for the week of <b>'
            || to_char(wk, 'YYYY-MM-DD') || '</b>. Can you help?</p>'
            || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer</a></p>' else '' end
        );
      end loop;
    end if;
  end if;

  select count(*) into n from public.coverage_requests where week_start_date = wk and status = 'open';
  return n;
end;
$$;

grant execute on function public.run_weekly_availability_check(boolean) to authenticated;
grant execute on function public.run_summarize_coverage(boolean) to authenticated;


-- ===== 20260620090000_student_pii：志愿者只能读学员姓名（email 收归管理员） =====
-- 学员 PII：志愿者不再能直接读取 students 表（其中含 email）。
-- 管理员仍可全权读写（students_admin_write 是 for all，已覆盖 SELECT）；
-- 志愿者改为通过 get_group_students() 只拿到「id + 姓名」，且仅限自己被分配的小组。

-- 1) 移除志愿者对 students 的直接读权限（删除「assigned_or_admin」select 策略）
drop policy if exists "students_select_assigned_or_admin" on public.students;

-- 2) 只返回姓名的安全函数：管理员或该组成员可调用；email 永不出库到志愿者端
create or replace function public.get_group_students(p_group_id uuid)
returns table (id uuid, full_name text)
language sql security definer set search_path = '' as $$
  select s.id, s.full_name
  from public.students s
  where s.group_id = p_group_id
    and (public.is_admin() or public.is_assigned_to_group(p_group_id))
  order by s.full_name;
$$;
grant execute on function public.get_group_students(uuid) to authenticated;


-- ===== 20260620100000_super_admin_manage_people：导入/删除学生与志愿者仅限 super_admin =====
-- 只有 super_admin 可以「上传(导入)/删除」学生与志愿者。
-- admin 仍可：查看报表/导出、管理小组分配、记考勤、查看名单——但不能导入或删除人。

-- ===== students：写操作(insert/update/delete)收归 super_admin；读保留给 admin =====
-- 说明：select 给 admin（报表/导出需要）；FOR ALL 的 super 策略覆盖增删改。
drop policy if exists "students_admin_write" on public.students;
drop policy if exists "students_select_admin" on public.students;
drop policy if exists "students_all_super" on public.students;

create policy "students_select_admin" on public.students
  for select to authenticated using (public.is_admin());
create policy "students_all_super" on public.students
  for all to authenticated using (public.is_super_admin()) with check (public.is_super_admin());

-- ===== 志愿者导入：super_admin only =====
create or replace function public.admin_import_volunteer(
  p_email     text,
  p_full_name text,
  p_phone     text,
  p_password  text,
  p_group_id  uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  uid uuid;
begin
  if not public.is_super_admin() then
    raise exception 'Super admin only';
  end if;
  if p_email is null or btrim(p_email) = '' then
    raise exception 'email is required';
  end if;

  select id into uid from auth.users where lower(email) = lower(btrim(p_email));

  if uid is null then
    if p_password is null or p_password = '' then
      raise exception 'password is required for a new volunteer';
    end if;
    uid := gen_random_uuid();
    insert into auth.users (
      instance_id, id, aud, role, email, encrypted_password,
      email_confirmed_at, created_at, updated_at,
      raw_app_meta_data, raw_user_meta_data, is_super_admin,
      confirmation_token, recovery_token, email_change_token_new, email_change
    ) values (
      '00000000-0000-0000-0000-000000000000', uid, 'authenticated', 'authenticated',
      lower(btrim(p_email)), crypt(p_password, gen_salt('bf')),
      now(), now(), now(),
      '{"provider":"email","providers":["email"]}',
      jsonb_build_object('full_name', coalesce(p_full_name, ''), 'role', 'volunteer', 'phone', p_phone),
      false, '', '', '', ''
    );
    insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
    values (gen_random_uuid(), uid, uid::text,
            jsonb_build_object('sub', uid::text, 'email', lower(btrim(p_email))), 'email', now(), now(), now());
  end if;

  insert into public.profiles (id, full_name, role, phone)
  values (uid, coalesce(p_full_name, ''), 'volunteer', p_phone)
  on conflict (id) do update
    set full_name = excluded.full_name, role = 'volunteer', phone = excluded.phone;

  if p_group_id is not null then
    insert into public.assignments (group_id, volunteer_id)
    values (p_group_id, uid)
    on conflict (group_id, volunteer_id) do nothing;
  end if;

  return uid;
end;
$$;

-- ===== 志愿者删除：super_admin only（仍禁止删自己 / 删 super_admin）=====
create or replace function public.admin_delete_volunteer(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  target_role text;
begin
  if not public.is_super_admin() then
    raise exception 'Super admin only';
  end if;
  if p_id = (select auth.uid()) then
    raise exception 'You cannot delete your own account';
  end if;
  select role into target_role from public.profiles where id = p_id;
  if target_role is null then
    raise exception 'User not found';
  end if;
  if target_role = 'super_admin' then
    raise exception 'A super admin cannot be deleted here';
  end if;
  delete from auth.users where id = p_id;
end;
$$;

grant execute on function public.admin_import_volunteer(text, text, text, text, uuid) to authenticated;
grant execute on function public.admin_delete_volunteer(uuid) to authenticated;


-- ===== 20260620110000_per_curriculum_reminders：提醒按课程(MMin 6/7)分发 =====
-- 提醒按课程(MMin 6 / MMin 7)分发：新增 p_curriculum 参数。
--   p_curriculum 为 null  → 全部志愿者(手动 "Run now" 用,行为不变)
--   p_curriculum = 'MMin 6' / 'MMin 7' → 只通知/发给被分配到该课程班级的志愿者，
--     且按「该课程」自己的上课周判断(两套课程休息周不同)。
-- cron 改为 4 个任务，见 pg_cron_setup.sql（或本文件末尾的重排程段）。

drop function if exists public.run_weekly_availability_check(boolean);
drop function if exists public.run_weekly_availability_check();
create or replace function public.run_weekly_availability_check(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk      date := public.next_week_monday();
  s       public.app_settings;
  n       integer := 0;
  app_url text;
  r       record;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  select * into s from public.app_settings where id;
  if s.reminders_enabled is distinct from true then return 0; end if;

  -- 下周一对（指定课程 / 任意课程）是否真实上课日；否则跳过
  if not exists (
    select 1 from public.class_sessions
    where session_date = wk and (p_curriculum is null or curriculum = p_curriculum)
  ) then
    return 0;
  end if;

  insert into public.availability (volunteer_id, week_start_date, is_available)
  select p.id, wk, null
  from public.profiles p
  where p.role = 'volunteer'
    and (p_curriculum is null or exists (
      select 1 from public.assignments a
      join public.groups g on g.id = a.group_id
      join public.cohorts c on c.id = g.cohort_id
      where a.volunteer_id = p.id and c.name like p_curriculum || '%'
    ))
  on conflict (volunteer_id, week_start_date) do nothing;

  insert into public.notifications (recipient_id, type, title, body)
  select p.id, 'weekly_check', 'Are you available next week?',
         'Please confirm whether you can supervise during the week of ' || to_char(wk, 'YYYY-MM-DD') || '.'
  from public.profiles p
  where p.role = 'volunteer'
    and (p_curriculum is null or exists (
      select 1 from public.assignments a
      join public.groups g on g.id = a.group_id
      join public.cohorts c on c.id = g.cohort_id
      where a.volunteer_id = p.id and c.name like p_curriculum || '%'
    ));
  get diagnostics n = row_count;

  if p_send_email then
    select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
    for r in
      select u.email, p.full_name
      from public.profiles p
      join auth.users u on u.id = p.id
      where p.role = 'volunteer' and u.email is not null
        and (p_curriculum is null or exists (
          select 1 from public.assignments a
          join public.groups g on g.id = a.group_id
          join public.cohorts c on c.id = g.cohort_id
          where a.volunteer_id = p.id and c.name like p_curriculum || '%'
        ))
    loop
      perform public.app_send_email(
        r.email,
        'APIIS — Are you available next week?',
        '<p>Hi ' || coalesce(r.full_name, '') || ',</p>'
          || '<p>Please confirm whether you can supervise during the week of <b>'
          || to_char(wk, 'YYYY-MM-DD') || '</b>.</p>'
          || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer</a></p>' else '' end
      );
    end loop;
  end if;

  return n;
end;
$$;

drop function if exists public.run_summarize_coverage(boolean);
drop function if exists public.run_summarize_coverage();
create or replace function public.run_summarize_coverage(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk       date := public.next_week_monday();
  n        integer := 0;
  app_url  text;
  r        record;
  has_open boolean;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  if not exists (
    select 1 from public.class_sessions
    where session_date = wk and (p_curriculum is null or curriculum = p_curriculum)
  ) then
    return 0;
  end if;

  -- 为「该课程中、被分配志愿者本周不可用」的小组建补位请求
  insert into public.coverage_requests (group_id, week_start_date, reason, status)
  select distinct a.group_id, wk, 'Assigned volunteer unavailable', 'open'
  from public.availability av
  join public.assignments a on a.volunteer_id = av.volunteer_id
  join public.groups g on g.id = a.group_id
  join public.cohorts c on c.id = g.cohort_id
  where av.week_start_date = wk and av.is_available = false
    and (p_curriculum is null or c.name like p_curriculum || '%')
  on conflict (group_id, week_start_date) do nothing;

  select exists (
    select 1 from public.coverage_requests cr
    join public.groups g on g.id = cr.group_id
    join public.cohorts c on c.id = g.cohort_id
    where cr.week_start_date = wk and cr.status = 'open'
      and (p_curriculum is null or c.name like p_curriculum || '%')
  ) into has_open;

  if has_open then
    insert into public.notifications (recipient_id, type, title, body)
    select p.id, 'coverage_request', 'Coverage needed',
           'Some groups need coverage for the week of ' || to_char(wk, 'YYYY-MM-DD') || '. Can you help?'
    from public.profiles p
    where p.role = 'volunteer'
      and (p_curriculum is null or exists (
        select 1 from public.assignments a
        join public.groups g on g.id = a.group_id
        join public.cohorts c on c.id = g.cohort_id
        where a.volunteer_id = p.id and c.name like p_curriculum || '%'
      ));

    if p_send_email then
      select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
      for r in
        select u.email, p.full_name
        from public.profiles p
        join auth.users u on u.id = p.id
        where p.role = 'volunteer' and u.email is not null
          and (p_curriculum is null or exists (
            select 1 from public.assignments a
            join public.groups g on g.id = a.group_id
            join public.cohorts c on c.id = g.cohort_id
            where a.volunteer_id = p.id and c.name like p_curriculum || '%'
          ))
      loop
        perform public.app_send_email(
          r.email,
          'APIIS — Coverage needed',
          '<p>Hi ' || coalesce(r.full_name, '') || ',</p>'
            || '<p>Some groups need coverage for the week of <b>'
            || to_char(wk, 'YYYY-MM-DD') || '</b>. Can you help?</p>'
            || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer</a></p>' else '' end
        );
      end loop;
    end if;
  end if;

  select count(*) into n
  from public.coverage_requests cr
  join public.groups g on g.id = cr.group_id
  join public.cohorts c on c.id = g.cohort_id
  where cr.week_start_date = wk and cr.status = 'open'
    and (p_curriculum is null or c.name like p_curriculum || '%');
  return n;
end;
$$;

grant execute on function public.run_weekly_availability_check(boolean, text) to authenticated;
grant execute on function public.run_summarize_coverage(boolean, text) to authenticated;


-- ===== 20260620120000_coverage_broadcast：补位广播版(覆盖全部课程缺口,收件人按天分课程) =====
-- 补位「广播版」：补位请求覆盖全部课程(MMin 6 & 7)的缺口；
--   p_curriculum 现在只用于筛选「通知/邮件的收件人」(周六发 MMin 6 志愿者、周日发 MMin 7 志愿者)。
--   任何志愿者都能认领任何小组(跨课程互补),通知量摊到两天。
-- 注：run_weekly_availability_check(可用性)仍按课程分发，不在此文件改动。

create or replace function public.run_summarize_coverage(
  p_send_email boolean default false,
  p_curriculum text default null  -- 仅筛选收件人；补位请求始终覆盖全部课程
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk       date := public.next_week_monday();
  n        integer := 0;
  app_url  text;
  r        record;
  has_open boolean;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  -- 下周一对「任意课程」都不是上课日 → 跳过
  if not exists (select 1 from public.class_sessions where session_date = wk) then
    return 0;
  end if;

  -- 为「本周不可用志愿者所在的小组」建补位请求（全部课程，不按 p_curriculum 过滤）
  insert into public.coverage_requests (group_id, week_start_date, reason, status)
  select distinct a.group_id, wk, 'Assigned volunteer unavailable', 'open'
  from public.availability av
  join public.assignments a on a.volunteer_id = av.volunteer_id
  where av.week_start_date = wk and av.is_available = false
  on conflict (group_id, week_start_date) do nothing;

  -- 本周是否有任何 open 补位（全部课程）
  select exists (
    select 1 from public.coverage_requests where week_start_date = wk and status = 'open'
  ) into has_open;

  if has_open then
    -- 收件人：p_curriculum 为空=全部；否则=被分配到该课程班级的志愿者
    insert into public.notifications (recipient_id, type, title, body)
    select p.id, 'coverage_request', 'Coverage needed',
           'Some groups need coverage for the week of ' || to_char(wk, 'YYYY-MM-DD') || '. Can you help?'
    from public.profiles p
    where p.role = 'volunteer'
      and (p_curriculum is null or exists (
        select 1 from public.assignments a
        join public.groups g on g.id = a.group_id
        join public.cohorts c on c.id = g.cohort_id
        where a.volunteer_id = p.id and c.name like p_curriculum || '%'
      ));

    if p_send_email then
      select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
      for r in
        select u.email, p.full_name
        from public.profiles p
        join auth.users u on u.id = p.id
        where p.role = 'volunteer' and u.email is not null
          and (p_curriculum is null or exists (
            select 1 from public.assignments a
            join public.groups g on g.id = a.group_id
            join public.cohorts c on c.id = g.cohort_id
            where a.volunteer_id = p.id and c.name like p_curriculum || '%'
          ))
      loop
        perform public.app_send_email(
          r.email,
          'APIIS — Coverage needed',
          '<p>Hi ' || coalesce(r.full_name, '') || ',</p>'
            || '<p>Some groups need coverage for the week of <b>'
            || to_char(wk, 'YYYY-MM-DD') || '</b>. Can you help?</p>'
            || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer</a></p>' else '' end
        );
      end loop;
    end if;
  end if;

  -- 返回本周 open 补位总数（全部课程）
  select count(*) into n from public.coverage_requests where week_start_date = wk and status = 'open';
  return n;
end;
$$;

grant execute on function public.run_summarize_coverage(boolean, text) to authenticated;


-- ===== 20260620130000_temporary_coverage：补位临时分配 + 每周三过期 =====
-- 补位改为「临时分配」：认领补位产生的分配带上 coverage_week（被补的那个周一）。
-- 每周三自动清除「被补周一已过去」的临时补位分配，避免小组长期累积补位人。
-- 常规/导入的分配 coverage_week 为 null，永远不受影响。
-- 注：本迁移之前已存在的补位分配 coverage_week 也是 null（无法可靠区分），如需清理请手动用 × 移除。

alter table public.assignments add column if not exists coverage_week date;
-- null = 常规(永久)分配；非 null = 针对该周一的临时补位分配

-- claim_coverage：认领时把 coverage_week 记到分配上（其余逻辑不变）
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

  update public.coverage_requests
    set status = 'covered', covered_by = uid
    where id = p_request_id;

  insert into public.assignments (group_id, volunteer_id, coverage_week)
    values (req.group_id, uid, req.week_start_date)
    on conflict (group_id, volunteer_id) do nothing;
end;
$$;

-- 每周三调用：清除「被补周一已过去」的临时补位分配
create or replace function public.expire_coverage_assignments()
returns integer
language plpgsql security definer set search_path = ''
as $$
declare n integer := 0;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;
  delete from public.assignments
  where coverage_week is not null and coverage_week < current_date;
  get diagnostics n = row_count;
  return n;
end;
$$;

grant execute on function public.claim_coverage(uuid) to authenticated;
grant execute on function public.expire_coverage_assignments() to authenticated;


-- ===== 20260622090000_feedback：志愿者反馈表 =====
-- 志愿者反馈：任何登录用户可提交;本人可看自己的,管理员可看/删全部。
create table if not exists public.feedback (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid references auth.users (id) on delete set null,
  full_name  text,                 -- 提交时的姓名快照(账号被删后仍可读)
  message    text not null,
  created_at timestamptz not null default now()
);
create index if not exists feedback_created_idx on public.feedback (created_at desc);

alter table public.feedback enable row level security;

drop policy if exists "feedback_insert_self" on public.feedback;
create policy "feedback_insert_self" on public.feedback
  for insert to authenticated with check (user_id = (select auth.uid()));

drop policy if exists "feedback_select_own_or_admin" on public.feedback;
create policy "feedback_select_own_or_admin" on public.feedback
  for select to authenticated using (user_id = (select auth.uid()) or public.is_admin());

drop policy if exists "feedback_admin_delete" on public.feedback;
create policy "feedback_admin_delete" on public.feedback
  for delete to authenticated using (public.is_admin());

grant select, insert, delete on public.feedback to authenticated;

-- ===== 20260622100000_feedback_resolved.sql =====
-- 反馈增加「已解决」状态：管理员可标记 resolved / 重新打开。
-- 沿用原有 select 策略(本人或管理员可看);只有管理员能改 resolved。
alter table public.feedback add column if not exists resolved boolean not null default false;
alter table public.feedback add column if not exists resolved_at timestamptz;

drop policy if exists "feedback_admin_update" on public.feedback;
create policy "feedback_admin_update" on public.feedback
  for update to authenticated using (public.is_admin()) with check (public.is_admin());

grant update on public.feedback to authenticated;

-- ===== 20260622110000_clear_assignments.sql =====
-- 一键清空所有「志愿者 → Group」分配（仅 super_admin）。
-- 用途：重传志愿者名单(含 Class/Group)前先清零，避免旧分配残留导致同一 Group 累积多人。
-- 删除 assignments 全表(含临时补位 coverage_week 行)；不影响志愿者账号、学生、出席记录。
create or replace function public.admin_clear_assignments()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare n integer := 0;
begin
  if not public.is_super_admin() then
    raise exception 'Super admin only';
  end if;
  -- 用 TRUNCATE 清空:启用了 safeupdate 的库会拒绝不带 WHERE 的 DELETE;TRUNCATE 不受其约束
  select count(*) into n from public.assignments;
  truncate table public.assignments;
  return n;
end;
$$;

grant execute on function public.admin_clear_assignments() to authenticated;

-- ===== 20260622120000_import_preserve_role.sql =====
-- 导入志愿者时不要降级已有用户的角色。
-- 之前 on conflict 会把 role 强制设回 'volunteer',导致「升级为 admin 的人，重传名单后被降回 volunteer」。
-- 改为：新账号仍是 volunteer(values 里的初始值),已存在的用户只更新姓名/电话,角色保持不变。
-- 仅此一处改动,函数签名与返回值不变。
create or replace function public.admin_import_volunteer(
  p_email     text,
  p_full_name text,
  p_phone     text,
  p_password  text,
  p_group_id  uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  uid uuid;
begin
  if not public.is_super_admin() then
    raise exception 'Super admin only';
  end if;
  if p_email is null or btrim(p_email) = '' then
    raise exception 'email is required';
  end if;

  select id into uid from auth.users where lower(email) = lower(btrim(p_email));

  if uid is null then
    if p_password is null or p_password = '' then
      raise exception 'password is required for a new volunteer';
    end if;
    uid := gen_random_uuid();
    insert into auth.users (
      instance_id, id, aud, role, email, encrypted_password,
      email_confirmed_at, created_at, updated_at,
      raw_app_meta_data, raw_user_meta_data, is_super_admin,
      confirmation_token, recovery_token, email_change_token_new, email_change
    ) values (
      '00000000-0000-0000-0000-000000000000', uid, 'authenticated', 'authenticated',
      lower(btrim(p_email)), crypt(p_password, gen_salt('bf')),
      now(), now(), now(),
      '{"provider":"email","providers":["email"]}',
      jsonb_build_object('full_name', coalesce(p_full_name, ''), 'role', 'volunteer', 'phone', p_phone),
      false, '', '', '', ''
    );
    insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
    values (gen_random_uuid(), uid, uid::text,
            jsonb_build_object('sub', uid::text, 'email', lower(btrim(p_email))), 'email', now(), now(), now());
  end if;

  -- 角色：新账号 = volunteer(下面 values);已存在用户不动其 role(保住 admin / super_admin)
  insert into public.profiles (id, full_name, role, phone)
  values (uid, coalesce(p_full_name, ''), 'volunteer', p_phone)
  on conflict (id) do update
    set full_name = excluded.full_name, phone = excluded.phone;

  if p_group_id is not null then
    insert into public.assignments (group_id, volunteer_id)
    values (p_group_id, uid)
    on conflict (group_id, volunteer_id) do nothing;
  end if;

  return uid;
end;
$$;

grant execute on function public.admin_import_volunteer(text, text, text, text, uuid) to authenticated;

-- ===== 20260622130000_assignment_source.sql =====
-- 区分分配来源,便于在组上用颜色区分三类人:
--   import   = 导入名单 / 本来的负责人  → 默认色
--   manual   = 管理员在界面手动指派      → 深蓝
--   补位(coverage)由 coverage_week 标识 → 浅绿(颜色优先级最高),故 source 只需区分 manual。
-- 已有数据默认 'import'(无法回溯区分历史上的手动指派,从此以后界面手动指派会标 'manual')。
alter table public.assignments
  add column if not exists source text not null default 'import'
  check (source in ('import', 'manual', 'coverage'));

-- ===== 20260622140000_admin_assign_syncs_coverage.sql =====
-- 管理员手动把人指派到某组时,同步该组未认领(open)的补位请求:
-- 标为已覆盖(covered),覆盖人 = 被指派的志愿者 → Scheduling → Coverage requests 即时反映。
-- 没有 open 请求时,仅建立普通(manual)分配,不影响其他。

-- 确保 source 列存在(与 20260622130000 一致,幂等)
alter table public.assignments
  add column if not exists source text not null default 'import'
  check (source in ('import', 'manual', 'coverage'));

create or replace function public.admin_assign_volunteer(p_group_id uuid, p_volunteer_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'Admins only';
  end if;

  -- 1) 建立永久分配(与界面手动指派一致,标记 manual → 组上显示深蓝)
  insert into public.assignments (group_id, volunteer_id, source)
  values (p_group_id, p_volunteer_id, 'manual')
  on conflict (group_id, volunteer_id) do nothing;

  -- 2) 同步:该组所有未认领的补位请求 → 已覆盖,覆盖人 = 被指派者
  update public.coverage_requests
    set status = 'covered', covered_by = p_volunteer_id
    where group_id = p_group_id and status = 'open';
end;
$$;

grant execute on function public.admin_assign_volunteer(uuid, uuid) to authenticated;

-- ===== 20260622150000_lock_down_email_rpcs.sql =====
-- 安全加固 H1 + H2:锁定邮件相关 RPC,关闭 anon/public 的直达入口。
-- 背景:Postgres 默认把函数 EXECUTE 授予 PUBLIC,本项目从未撤销 → 任何持 anon key 者(前端公开)可直接:
--   · 调 app_send_email,用机构已验证域名群发任意邮件(H1);
--   · 调 run_*,触发邮件群发 + 写数据——其旧门控 `auth.uid() is not null and not is_admin()`
--     对「未登录(anon, auth.uid() 为 null)」不生效,故 anon 能绕过(H2)。

-- 1) 清理 run_* 的历史重载(0 参 / 1 参),只保留当前 (boolean, text)。
--    cron 调用的是 2 参版本,不受影响;前端「Run now」(无参调用)今后解析到当前(按课程)版本。
drop function if exists public.run_weekly_availability_check();
drop function if exists public.run_weekly_availability_check(boolean);
drop function if exists public.run_summarize_coverage();
drop function if exists public.run_summarize_coverage(boolean);

-- 2) H1:app_send_email 不对外开放。仅供 SECURITY DEFINER 的 run_*(以 owner 身份)内部调用,
--    cron / 管理员触发 run_* 的发信链路照常工作;任何客户端直调被拒。
revoke execute on function public.app_send_email(text, text, text) from public, anon, authenticated;

-- 3) H2:run_* 仅 authenticated 可调(内部门控仍会拦下非管理员);撤销 anon / public 直达。
--    cron 以 job owner 身份运行,不依赖这些 grant,照常工作。
revoke execute on function public.run_weekly_availability_check(boolean, text) from public, anon;
revoke execute on function public.run_summarize_coverage(boolean, text) from public, anon;
grant  execute on function public.run_weekly_availability_check(boolean, text) to authenticated;
grant  execute on function public.run_summarize_coverage(boolean, text) to authenticated;

-- ===== 20260623100000_per_group_availability.sql =====
-- 可用性改为「按组」:每个志愿者对自己负责的「每个组、每周」各回复一次。
-- 补位随之变精准——只对志愿者「标记不可用的那个组」建补位,且仅限那周真有课的组。

-- ============ 1) availability 表:加 group_id,唯一键改为 (volunteer, group, week) ============
alter table public.availability
  add column if not exists group_id uuid references public.groups (id) on delete cascade;

-- 旧的「每人每周一条、无 group」数据已无意义,清空(带 WHERE 兼容 safeupdate)
delete from public.availability where group_id is null;

alter table public.availability alter column group_id set not null;
alter table public.availability drop constraint if exists availability_volunteer_id_week_start_date_key;
alter table public.availability
  add constraint availability_vol_group_week_key unique (volunteer_id, group_id, week_start_date);

-- ============ 2) 可用性提醒:按 (志愿者 × 其负责的组) 预置「待回复」行 ============
create or replace function public.run_weekly_availability_check(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk      date := public.next_week_monday();
  s       public.app_settings;
  n       integer := 0;
  app_url text;
  r       record;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  select * into s from public.app_settings where id;
  if s.reminders_enabled is distinct from true then return 0; end if;

  if not exists (
    select 1 from public.class_sessions
    where session_date = wk and (p_curriculum is null or curriculum = p_curriculum)
  ) then
    return 0;
  end if;

  -- 按「志愿者 × 其负责(永久)的组」预置待回复行(coverage_week 为 null = 常驻负责人)
  insert into public.availability (volunteer_id, group_id, week_start_date, is_available)
  select distinct a.volunteer_id, a.group_id, wk, null
  from public.assignments a
  join public.groups g on g.id = a.group_id
  join public.cohorts c on c.id = g.cohort_id
  join public.profiles p on p.id = a.volunteer_id
  where p.role = 'volunteer'
    and a.coverage_week is null
    and (p_curriculum is null or c.name like p_curriculum || '%')
  on conflict (volunteer_id, group_id, week_start_date) do nothing;

  insert into public.notifications (recipient_id, type, title, body)
  select p.id, 'weekly_check', 'Are you available next week?',
         'Please confirm, for each of your groups, whether you can supervise during the week of '
         || to_char(wk, 'YYYY-MM-DD') || '.'
  from public.profiles p
  where p.role = 'volunteer'
    and (p_curriculum is null or exists (
      select 1 from public.assignments a
      join public.groups g on g.id = a.group_id
      join public.cohorts c on c.id = g.cohort_id
      where a.volunteer_id = p.id and c.name like p_curriculum || '%'
    ));
  get diagnostics n = row_count;

  if p_send_email then
    select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
    for r in
      select u.email, p.full_name
      from public.profiles p
      join auth.users u on u.id = p.id
      where p.role = 'volunteer' and u.email is not null
        and (p_curriculum is null or exists (
          select 1 from public.assignments a
          join public.groups g on g.id = a.group_id
          join public.cohorts c on c.id = g.cohort_id
          where a.volunteer_id = p.id and c.name like p_curriculum || '%'
        ))
    loop
      perform public.app_send_email(
        r.email,
        'APIIS — Are you available next week?',
        '<p>Hi ' || coalesce(r.full_name, '') || ',</p>'
          || '<p>Please confirm, for each of your groups, whether you can supervise during the week of <b>'
          || to_char(wk, 'YYYY-MM-DD') || '</b>.</p>'
          || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer</a></p>' else '' end
      );
    end loop;
  end if;

  return n;
end;
$$;

-- ============ 3) 补位征集:按「不可用的那个组」建补位(仅限那周有课的组)============
create or replace function public.run_summarize_coverage(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk       date := public.next_week_monday();
  n        integer := 0;
  app_url  text;
  r        record;
  has_open boolean;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  if not exists (select 1 from public.class_sessions where session_date = wk) then
    return 0;
  end if;

  -- 按组:志愿者对「该组」标记不可用 → 给该组建补位(仅当该组所属课程那周有课)
  insert into public.coverage_requests (group_id, week_start_date, reason, status)
  select distinct av.group_id, wk, 'Assigned volunteer unavailable', 'open'
  from public.availability av
  join public.groups g on g.id = av.group_id
  join public.cohorts c on c.id = g.cohort_id
  where av.week_start_date = wk
    and av.is_available = false
    and exists (
      select 1 from public.class_sessions cs
      where cs.session_date = wk and cs.curriculum = left(c.name, 6)
    )
  on conflict (group_id, week_start_date) do nothing;

  select exists (
    select 1 from public.coverage_requests where week_start_date = wk and status = 'open'
  ) into has_open;

  if has_open then
    insert into public.notifications (recipient_id, type, title, body)
    select p.id, 'coverage_request', 'Coverage needed',
           'Some groups need coverage for the week of ' || to_char(wk, 'YYYY-MM-DD') || '. Can you help?'
    from public.profiles p
    where p.role = 'volunteer'
      and (p_curriculum is null or exists (
        select 1 from public.assignments a
        join public.groups g on g.id = a.group_id
        join public.cohorts c on c.id = g.cohort_id
        where a.volunteer_id = p.id and c.name like p_curriculum || '%'
      ));

    if p_send_email then
      select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
      for r in
        select u.email, p.full_name
        from public.profiles p
        join auth.users u on u.id = p.id
        where p.role = 'volunteer' and u.email is not null
          and (p_curriculum is null or exists (
            select 1 from public.assignments a
            join public.groups g on g.id = a.group_id
            join public.cohorts c on c.id = g.cohort_id
            where a.volunteer_id = p.id and c.name like p_curriculum || '%'
          ))
      loop
        perform public.app_send_email(
          r.email,
          'APIIS — Coverage needed',
          '<p>Hi ' || coalesce(r.full_name, '') || ',</p>'
            || '<p>Some groups need coverage for the week of <b>'
            || to_char(wk, 'YYYY-MM-DD') || '</b>. Can you help?</p>'
            || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer</a></p>' else '' end
        );
      end loop;
    end if;
  end if;

  select count(*) into n from public.coverage_requests where week_start_date = wk and status = 'open';
  return n;
end;
$$;

-- ===== 20260625090000_fix_availability_null_cast.sql =====
-- 修复:per-group 可用性预置 INSERT 用了裸 null,在 SELECT DISTINCT 下被推断为 text,
-- 插入 boolean 列 is_available 时报错(导致周四 availability cron 失败、未发信)。改为 null::boolean。
create or replace function public.run_weekly_availability_check(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk      date := public.next_week_monday();
  s       public.app_settings;
  n       integer := 0;
  app_url text;
  r       record;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  select * into s from public.app_settings where id;
  if s.reminders_enabled is distinct from true then return 0; end if;

  if not exists (
    select 1 from public.class_sessions
    where session_date = wk and (p_curriculum is null or curriculum = p_curriculum)
  ) then
    return 0;
  end if;

  insert into public.availability (volunteer_id, group_id, week_start_date, is_available)
  select distinct a.volunteer_id, a.group_id, wk, null::boolean
  from public.assignments a
  join public.groups g on g.id = a.group_id
  join public.cohorts c on c.id = g.cohort_id
  join public.profiles p on p.id = a.volunteer_id
  where p.role = 'volunteer'
    and a.coverage_week is null
    and (p_curriculum is null or c.name like p_curriculum || '%')
  on conflict (volunteer_id, group_id, week_start_date) do nothing;

  insert into public.notifications (recipient_id, type, title, body)
  select p.id, 'weekly_check', 'Are you available next week?',
         'Please confirm, for each of your groups, whether you can supervise during the week of '
         || to_char(wk, 'YYYY-MM-DD') || '.'
  from public.profiles p
  where p.role = 'volunteer'
    and (p_curriculum is null or exists (
      select 1 from public.assignments a
      join public.groups g on g.id = a.group_id
      join public.cohorts c on c.id = g.cohort_id
      where a.volunteer_id = p.id and c.name like p_curriculum || '%'
    ));
  get diagnostics n = row_count;

  if p_send_email then
    select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
    for r in
      select u.email, p.full_name
      from public.profiles p
      join auth.users u on u.id = p.id
      where p.role = 'volunteer' and u.email is not null
        and (p_curriculum is null or exists (
          select 1 from public.assignments a
          join public.groups g on g.id = a.group_id
          join public.cohorts c on c.id = g.cohort_id
          where a.volunteer_id = p.id and c.name like p_curriculum || '%'
        ))
    loop
      perform public.app_send_email(
        r.email,
        'APIIS — Are you available next week?',
        '<p>Hi ' || coalesce(r.full_name, '') || ',</p>'
          || '<p>Please confirm, for each of your groups, whether you can supervise during the week of <b>'
          || to_char(wk, 'YYYY-MM-DD') || '</b>.</p>'
          || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer</a></p>' else '' end
      );
    end loop;
  end if;

  return n;
end;
$$;

-- ===== 20260625100000_resend_batch_send.sql =====
-- 修复 Resend 限流(2 封/秒):提醒原本逐封发,几十上百封瞬间打出 → 大量 429。
-- 改用 Resend 批量接口 /emails/batch:每个请求最多 100 封 → 一次群发只需 1–2 个请求。

-- 批量发送:p_emails 是 [{to, subject, html}, ...];按 100 封一批 POST 到 /emails/batch。
create or replace function public.app_send_email_batch(p_emails jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  api_key    text;
  from_email text;
  total      int;
  i          int := 0;
  chunk      jsonb;
begin
  if p_emails is null or jsonb_typeof(p_emails) <> 'array' then return; end if;
  total := jsonb_array_length(p_emails);
  if total = 0 then return; end if;

  select decrypted_secret into api_key    from vault.decrypted_secrets where name = 'resend_api_key';
  select decrypted_secret into from_email from vault.decrypted_secrets where name = 'resend_from_email';
  if api_key is null or from_email is null then return; end if;

  while i < total loop
    select jsonb_agg(
             jsonb_build_object('from', from_email,
                                'to', q.value->>'to',
                                'subject', q.value->>'subject',
                                'html', q.value->>'html'))
      into chunk
    from (
      select value, ordinality
      from jsonb_array_elements(p_emails) with ordinality
    ) q
    where q.ordinality > i and q.ordinality <= i + 100;

    if chunk is not null then
      perform net.http_post(
        url     := 'https://api.resend.com/emails/batch',
        headers := jsonb_build_object('Authorization', 'Bearer ' || api_key, 'Content-Type', 'application/json'),
        body    := chunk
      );
    end if;
    i := i + 100;
  end loop;
end;
$$;
-- 与 app_send_email 一样:不对外开放,仅供 SECURITY DEFINER 内部链路(以 owner 身份)调用
revoke execute on function public.app_send_email_batch(jsonb) from public, anon, authenticated;

-- ===== run_weekly_availability_check:邮件改批量发 =====
create or replace function public.run_weekly_availability_check(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk          date := public.next_week_monday();
  s           public.app_settings;
  n           integer := 0;
  app_url     text;
  email_batch jsonb;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;
  select * into s from public.app_settings where id;
  if s.reminders_enabled is distinct from true then return 0; end if;
  if not exists (
    select 1 from public.class_sessions
    where session_date = wk and (p_curriculum is null or curriculum = p_curriculum)
  ) then
    return 0;
  end if;

  insert into public.availability (volunteer_id, group_id, week_start_date, is_available)
  select distinct a.volunteer_id, a.group_id, wk, null::boolean
  from public.assignments a
  join public.groups g on g.id = a.group_id
  join public.cohorts c on c.id = g.cohort_id
  join public.profiles p on p.id = a.volunteer_id
  where p.role = 'volunteer' and a.coverage_week is null
    and (p_curriculum is null or c.name like p_curriculum || '%')
  on conflict (volunteer_id, group_id, week_start_date) do nothing;

  insert into public.notifications (recipient_id, type, title, body)
  select p.id, 'weekly_check', 'Are you available next week?',
         'Please confirm, for each of your groups, whether you can supervise during the week of '
         || to_char(wk, 'YYYY-MM-DD') || '.'
  from public.profiles p
  where p.role = 'volunteer'
    and (p_curriculum is null or exists (
      select 1 from public.assignments a
      join public.groups g on g.id = a.group_id
      join public.cohorts c on c.id = g.cohort_id
      where a.volunteer_id = p.id and c.name like p_curriculum || '%'
    ));
  get diagnostics n = row_count;

  if p_send_email then
    select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
    select coalesce(jsonb_agg(jsonb_build_object(
             'to', u.email,
             'subject', 'APIIS — Are you available next week?',
             'html', '<p>Hi ' || coalesce(p.full_name, '') || ',</p>'
                     || '<p>Please confirm, for each of your groups, whether you can supervise during the week of <b>'
                     || to_char(wk, 'YYYY-MM-DD') || '</b>.</p>'
                     || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer</a></p>' else '' end
           )), '[]'::jsonb)
      into email_batch
    from public.profiles p
    join auth.users u on u.id = p.id
    where p.role = 'volunteer' and u.email is not null
      and (p_curriculum is null or exists (
        select 1 from public.assignments a
        join public.groups g on g.id = a.group_id
        join public.cohorts c on c.id = g.cohort_id
        where a.volunteer_id = p.id and c.name like p_curriculum || '%'
      ));
    perform public.app_send_email_batch(email_batch);
  end if;

  return n;
end;
$$;

-- ===== run_summarize_coverage:邮件改批量发 =====
create or replace function public.run_summarize_coverage(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk          date := public.next_week_monday();
  n           integer := 0;
  app_url     text;
  email_batch jsonb;
  has_open    boolean;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;
  if not exists (select 1 from public.class_sessions where session_date = wk) then
    return 0;
  end if;

  insert into public.coverage_requests (group_id, week_start_date, reason, status)
  select distinct av.group_id, wk, 'Assigned volunteer unavailable', 'open'
  from public.availability av
  join public.groups g on g.id = av.group_id
  join public.cohorts c on c.id = g.cohort_id
  where av.week_start_date = wk and av.is_available = false
    and exists (select 1 from public.class_sessions cs where cs.session_date = wk and cs.curriculum = left(c.name, 6))
  on conflict (group_id, week_start_date) do nothing;

  select exists (select 1 from public.coverage_requests where week_start_date = wk and status = 'open') into has_open;

  if has_open then
    insert into public.notifications (recipient_id, type, title, body)
    select p.id, 'coverage_request', 'Coverage needed',
           'Some groups need coverage for the week of ' || to_char(wk, 'YYYY-MM-DD') || '. Can you help?'
    from public.profiles p
    where p.role = 'volunteer'
      and (p_curriculum is null or exists (
        select 1 from public.assignments a
        join public.groups g on g.id = a.group_id
        join public.cohorts c on c.id = g.cohort_id
        where a.volunteer_id = p.id and c.name like p_curriculum || '%'
      ));

    if p_send_email then
      select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
      select coalesce(jsonb_agg(jsonb_build_object(
               'to', u.email,
               'subject', 'APIIS — Coverage needed',
               'html', '<p>Hi ' || coalesce(p.full_name, '') || ',</p>'
                       || '<p>Some groups need coverage for the week of <b>' || to_char(wk, 'YYYY-MM-DD') || '</b>. Can you help?</p>'
                       || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer</a></p>' else '' end
             )), '[]'::jsonb)
        into email_batch
      from public.profiles p
      join auth.users u on u.id = p.id
      where p.role = 'volunteer' and u.email is not null
        and (p_curriculum is null or exists (
          select 1 from public.assignments a
          join public.groups g on g.id = a.group_id
          join public.cohorts c on c.id = g.cohort_id
          where a.volunteer_id = p.id and c.name like p_curriculum || '%'
        ));
      perform public.app_send_email_batch(email_batch);
    end if;
  end if;

  select count(*) into n from public.coverage_requests where week_start_date = wk and status = 'open';
  return n;
end;
$$;

-- ===== 20260625110000_ensure_availability_constraint.sql =====
-- 兜底:确保 availability 的 (volunteer_id, group_id, week_start_date) 唯一约束存在。
-- 背景:按组可用性迁移(20260623100000)的「加唯一约束」步骤在某线上库未生效,
-- 导致点 available 时 upsert 报 "no unique or exclusion constraint matching the ON CONFLICT specification"。
-- 本迁移幂等:列/非空/去重/约束都先判断再处理,反复运行安全。

alter table public.availability add column if not exists group_id uuid references public.groups (id) on delete cascade;

-- 清掉没有 group 的旧行(每人每周一条的遗留)
delete from public.availability where group_id is null;

-- 去重:同一 (volunteer, group, week) 只保留一条,否则加唯一约束会失败
delete from public.availability a
using public.availability b
where a.ctid < b.ctid
  and a.volunteer_id = b.volunteer_id
  and a.group_id = b.group_id
  and a.week_start_date = b.week_start_date;

alter table public.availability alter column group_id set not null;
alter table public.availability drop constraint if exists availability_volunteer_id_week_start_date_key;
alter table public.availability drop constraint if exists availability_vol_group_week_key;
alter table public.availability add constraint availability_vol_group_week_key unique (volunteer_id, group_id, week_start_date);

-- ===== 20260625120000_reminder_list_groups.sql =====
-- 提醒邮件里列出具体的 Class — Group,便于同一天带多组的志愿者区分。
-- 可用性邮件:列出收件人(本课程)的组;补位邮件:列出本周需补位的组。
-- 基于批量发送版本(20260625100000),仅改邮件 HTML。

create or replace function public.run_weekly_availability_check(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk          date := public.next_week_monday();
  s           public.app_settings;
  n           integer := 0;
  app_url     text;
  email_batch jsonb;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;
  select * into s from public.app_settings where id;
  if s.reminders_enabled is distinct from true then return 0; end if;
  if not exists (
    select 1 from public.class_sessions
    where session_date = wk and (p_curriculum is null or curriculum = p_curriculum)
  ) then
    return 0;
  end if;

  insert into public.availability (volunteer_id, group_id, week_start_date, is_available)
  select distinct a.volunteer_id, a.group_id, wk, null::boolean
  from public.assignments a
  join public.groups g on g.id = a.group_id
  join public.cohorts c on c.id = g.cohort_id
  join public.profiles p on p.id = a.volunteer_id
  where p.role = 'volunteer' and a.coverage_week is null
    and (p_curriculum is null or c.name like p_curriculum || '%')
  on conflict (volunteer_id, group_id, week_start_date) do nothing;

  insert into public.notifications (recipient_id, type, title, body)
  select p.id, 'weekly_check', 'Are you available next week?',
         'Please confirm, for each of your groups, whether you can supervise during the week of '
         || to_char(wk, 'YYYY-MM-DD') || '.'
  from public.profiles p
  where p.role = 'volunteer'
    and (p_curriculum is null or exists (
      select 1 from public.assignments a
      join public.groups g on g.id = a.group_id
      join public.cohorts c on c.id = g.cohort_id
      where a.volunteer_id = p.id and c.name like p_curriculum || '%'
    ));
  get diagnostics n = row_count;

  if p_send_email then
    select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
    select coalesce(jsonb_agg(jsonb_build_object(
             'to', u.email,
             'subject', 'APIIS — Are you available next week?',
             'html', '<p>Hi ' || coalesce(p.full_name, '') || ',</p>'
                     || '<p>Please confirm whether you can supervise the following next week (week of <b>'
                     || to_char(wk, 'YYYY-MM-DD') || '</b>):</p>'
                     || '<ul>' || coalesce((
                          select string_agg('<li>' || c2.name || ' — ' || g2.name || '</li>', '' order by c2.name, g2.name)
                          from public.assignments a2
                          join public.groups g2 on g2.id = a2.group_id
                          join public.cohorts c2 on c2.id = g2.cohort_id
                          where a2.volunteer_id = p.id and a2.coverage_week is null
                            and (p_curriculum is null or c2.name like p_curriculum || '%')
                        ), '<li>your assigned group(s)</li>') || '</ul>'
                     || '<p>Open the app to answer Yes/No for each group:</p>'
                     || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer</a></p>' else '' end
           )), '[]'::jsonb)
      into email_batch
    from public.profiles p
    join auth.users u on u.id = p.id
    where p.role = 'volunteer' and u.email is not null
      and (p_curriculum is null or exists (
        select 1 from public.assignments a
        join public.groups g on g.id = a.group_id
        join public.cohorts c on c.id = g.cohort_id
        where a.volunteer_id = p.id and c.name like p_curriculum || '%'
      ));
    perform public.app_send_email_batch(email_batch);
  end if;

  return n;
end;
$$;

create or replace function public.run_summarize_coverage(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk          date := public.next_week_monday();
  n           integer := 0;
  app_url     text;
  email_batch jsonb;
  has_open    boolean;
  open_html   text;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;
  if not exists (select 1 from public.class_sessions where session_date = wk) then
    return 0;
  end if;

  insert into public.coverage_requests (group_id, week_start_date, reason, status)
  select distinct av.group_id, wk, 'Assigned volunteer unavailable', 'open'
  from public.availability av
  join public.groups g on g.id = av.group_id
  join public.cohorts c on c.id = g.cohort_id
  where av.week_start_date = wk and av.is_available = false
    and exists (select 1 from public.class_sessions cs where cs.session_date = wk and cs.curriculum = left(c.name, 6))
  on conflict (group_id, week_start_date) do nothing;

  select exists (select 1 from public.coverage_requests where week_start_date = wk and status = 'open') into has_open;

  if has_open then
    insert into public.notifications (recipient_id, type, title, body)
    select p.id, 'coverage_request', 'Coverage needed',
           'Some groups need coverage for the week of ' || to_char(wk, 'YYYY-MM-DD') || '. Can you help?'
    from public.profiles p
    where p.role = 'volunteer'
      and (p_curriculum is null or exists (
        select 1 from public.assignments a
        join public.groups g on g.id = a.group_id
        join public.cohorts c on c.id = g.cohort_id
        where a.volunteer_id = p.id and c.name like p_curriculum || '%'
      ));

    if p_send_email then
      select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';

      -- 本周需补位的具体组(对所有收件人相同)
      select coalesce(string_agg('<li>' || c.name || ' — ' || g.name || '</li>', '' order by c.name, g.name), '')
        into open_html
      from public.coverage_requests cr
      join public.groups g on g.id = cr.group_id
      join public.cohorts c on c.id = g.cohort_id
      where cr.week_start_date = wk and cr.status = 'open';

      select coalesce(jsonb_agg(jsonb_build_object(
               'to', u.email,
               'subject', 'APIIS — Coverage needed',
               'html', '<p>Hi ' || coalesce(p.full_name, '') || ',</p>'
                       || '<p>These groups need coverage for the week of <b>' || to_char(wk, 'YYYY-MM-DD') || '</b>. Can you help?</p>'
                       || '<ul>' || open_html || '</ul>'
                       || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer to claim</a></p>' else '' end
             )), '[]'::jsonb)
        into email_batch
      from public.profiles p
      join auth.users u on u.id = p.id
      where p.role = 'volunteer' and u.email is not null
        and (p_curriculum is null or exists (
          select 1 from public.assignments a
          join public.groups g on g.id = a.group_id
          join public.cohorts c on c.id = g.cohort_id
          where a.volunteer_id = p.id and c.name like p_curriculum || '%'
        ));
      perform public.app_send_email_batch(email_batch);
    end if;
  end if;

  select count(*) into n from public.coverage_requests where week_start_date = wk and status = 'open';
  return n;
end;
$$;

-- ===== 20260629100000_group_check_marks.sql =====
-- 管理员临时标记:某组「原负责志愿者本周到没到」。纯管理用途,不计入出勤/任何统计。
-- 每周三由 cron 清空(见 pg_cron_setup.sql 的 clear-group-checkmarks)。
create table if not exists public.group_check_marks (
  group_id  uuid primary key references public.groups (id) on delete cascade,
  status    text not null check (status in ('present', 'absent')),
  marked_at timestamptz not null default now()
);

alter table public.group_check_marks enable row level security;

drop policy if exists "gcm_admin_all" on public.group_check_marks;
create policy "gcm_admin_all" on public.group_check_marks
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

grant select, insert, update, delete on public.group_check_marks to authenticated;

-- 每周三清空(临时标记,不留存)。TRUNCATE 不受 safeupdate 约束。
create or replace function public.clear_group_check_marks()
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;
  truncate table public.group_check_marks;
end;
$$;
grant execute on function public.clear_group_check_marks() to authenticated;
revoke execute on function public.clear_group_check_marks() from public, anon;

-- ===== 20260701100000_clear_manual_assignments.sql =====
-- 每周三清空「管理员手动指派」的分配(source='manual',蓝色徽章),只保留导入(roster)的原负责人。
-- 补位(coverage_week 非空)由 expire_coverage_assignments 单独处理,不在此函数内。
create or replace function public.clear_manual_assignments()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare n integer := 0;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;
  delete from public.assignments where source = 'manual';
  get diagnostics n = row_count;
  return n;
end;
$$;
grant execute on function public.clear_manual_assignments() to authenticated;
revoke execute on function public.clear_manual_assignments() from public, anon;

-- ===== 20260701110000_email_link_text.sql =====
-- 邮件里的链接文字改为 "Open APIIS Volunteer APP"(补位邮件加 "to claim")。
-- 基于 20260625120000(批量发送 + 列出分组),仅改链接文字。

create or replace function public.run_weekly_availability_check(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk          date := public.next_week_monday();
  s           public.app_settings;
  n           integer := 0;
  app_url     text;
  email_batch jsonb;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;
  select * into s from public.app_settings where id;
  if s.reminders_enabled is distinct from true then return 0; end if;
  if not exists (
    select 1 from public.class_sessions
    where session_date = wk and (p_curriculum is null or curriculum = p_curriculum)
  ) then
    return 0;
  end if;

  insert into public.availability (volunteer_id, group_id, week_start_date, is_available)
  select distinct a.volunteer_id, a.group_id, wk, null::boolean
  from public.assignments a
  join public.groups g on g.id = a.group_id
  join public.cohorts c on c.id = g.cohort_id
  join public.profiles p on p.id = a.volunteer_id
  where p.role = 'volunteer' and a.coverage_week is null
    and (p_curriculum is null or c.name like p_curriculum || '%')
  on conflict (volunteer_id, group_id, week_start_date) do nothing;

  insert into public.notifications (recipient_id, type, title, body)
  select p.id, 'weekly_check', 'Are you available next week?',
         'Please confirm, for each of your groups, whether you can supervise during the week of '
         || to_char(wk, 'YYYY-MM-DD') || '.'
  from public.profiles p
  where p.role = 'volunteer'
    and (p_curriculum is null or exists (
      select 1 from public.assignments a
      join public.groups g on g.id = a.group_id
      join public.cohorts c on c.id = g.cohort_id
      where a.volunteer_id = p.id and c.name like p_curriculum || '%'
    ));
  get diagnostics n = row_count;

  if p_send_email then
    select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';
    select coalesce(jsonb_agg(jsonb_build_object(
             'to', u.email,
             'subject', 'APIIS — Are you available next week?',
             'html', '<p>Hi ' || coalesce(p.full_name, '') || ',</p>'
                     || '<p>Please confirm whether you can supervise the following next week (week of <b>'
                     || to_char(wk, 'YYYY-MM-DD') || '</b>):</p>'
                     || '<ul>' || coalesce((
                          select string_agg('<li>' || c2.name || ' — ' || g2.name || '</li>', '' order by c2.name, g2.name)
                          from public.assignments a2
                          join public.groups g2 on g2.id = a2.group_id
                          join public.cohorts c2 on c2.id = g2.cohort_id
                          where a2.volunteer_id = p.id and a2.coverage_week is null
                            and (p_curriculum is null or c2.name like p_curriculum || '%')
                        ), '<li>your assigned group(s)</li>') || '</ul>'
                     || '<p>Open the app to answer Yes/No for each group:</p>'
                     || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer APP</a></p>' else '' end
           )), '[]'::jsonb)
      into email_batch
    from public.profiles p
    join auth.users u on u.id = p.id
    where p.role = 'volunteer' and u.email is not null
      and (p_curriculum is null or exists (
        select 1 from public.assignments a
        join public.groups g on g.id = a.group_id
        join public.cohorts c on c.id = g.cohort_id
        where a.volunteer_id = p.id and c.name like p_curriculum || '%'
      ));
    perform public.app_send_email_batch(email_batch);
  end if;

  return n;
end;
$$;

create or replace function public.run_summarize_coverage(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk          date := public.next_week_monday();
  n           integer := 0;
  app_url     text;
  email_batch jsonb;
  has_open    boolean;
  open_html   text;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;
  if not exists (select 1 from public.class_sessions where session_date = wk) then
    return 0;
  end if;

  insert into public.coverage_requests (group_id, week_start_date, reason, status)
  select distinct av.group_id, wk, 'Assigned volunteer unavailable', 'open'
  from public.availability av
  join public.groups g on g.id = av.group_id
  join public.cohorts c on c.id = g.cohort_id
  where av.week_start_date = wk and av.is_available = false
    and exists (select 1 from public.class_sessions cs where cs.session_date = wk and cs.curriculum = left(c.name, 6))
  on conflict (group_id, week_start_date) do nothing;

  select exists (select 1 from public.coverage_requests where week_start_date = wk and status = 'open') into has_open;

  if has_open then
    insert into public.notifications (recipient_id, type, title, body)
    select p.id, 'coverage_request', 'Coverage needed',
           'Some groups need coverage for the week of ' || to_char(wk, 'YYYY-MM-DD') || '. Can you help?'
    from public.profiles p
    where p.role = 'volunteer'
      and (p_curriculum is null or exists (
        select 1 from public.assignments a
        join public.groups g on g.id = a.group_id
        join public.cohorts c on c.id = g.cohort_id
        where a.volunteer_id = p.id and c.name like p_curriculum || '%'
      ));

    if p_send_email then
      select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';

      select coalesce(string_agg('<li>' || c.name || ' — ' || g.name || '</li>', '' order by c.name, g.name), '')
        into open_html
      from public.coverage_requests cr
      join public.groups g on g.id = cr.group_id
      join public.cohorts c on c.id = g.cohort_id
      where cr.week_start_date = wk and cr.status = 'open';

      select coalesce(jsonb_agg(jsonb_build_object(
               'to', u.email,
               'subject', 'APIIS — Coverage needed',
               'html', '<p>Hi ' || coalesce(p.full_name, '') || ',</p>'
                       || '<p>These groups need coverage for the week of <b>' || to_char(wk, 'YYYY-MM-DD') || '</b>. Can you help?</p>'
                       || '<ul>' || open_html || '</ul>'
                       || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer APP to claim</a></p>' else '' end
             )), '[]'::jsonb)
        into email_batch
      from public.profiles p
      join auth.users u on u.id = p.id
      where p.role = 'volunteer' and u.email is not null
        and (p_curriculum is null or exists (
          select 1 from public.assignments a
          join public.groups g on g.id = a.group_id
          join public.cohorts c on c.id = g.cohort_id
          where a.volunteer_id = p.id and c.name like p_curriculum || '%'
        ));
      perform public.app_send_email_batch(email_batch);
    end if;
  end if;

  select count(*) into n from public.coverage_requests where week_start_date = wk and status = 'open';
  return n;
end;
$$;

-- ===== 20260701120000_coverage_one_per_week.sql =====
-- 补位:每人每周最多认领 1 个组。认领前检查该志愿者本周(coverage_week=被补周一)是否已认领过。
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
grant execute on function public.claim_coverage(uuid) to authenticated;

-- ===== 20260701130000_coverage_recipients_available.sql =====
-- 补位征集的收件人改为「本周回复了 available 的志愿者」(某个组标了 is_available=true 即算)。
-- 补位缺口的创建逻辑不变(仍按 is_available=false 的组);仅改「通知/邮件发给谁」。
-- 基于 20260701110000(链接文字 + 批量发送 + 列出分组)。
create or replace function public.run_summarize_coverage(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk          date := public.next_week_monday();
  n           integer := 0;
  app_url     text;
  email_batch jsonb;
  has_open    boolean;
  open_html   text;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;
  if not exists (select 1 from public.class_sessions where session_date = wk) then
    return 0;
  end if;

  -- 缺口:某组的原负责人本周标了不可用 → 建补位(仅那周有课的组)
  insert into public.coverage_requests (group_id, week_start_date, reason, status)
  select distinct av.group_id, wk, 'Assigned volunteer unavailable', 'open'
  from public.availability av
  join public.groups g on g.id = av.group_id
  join public.cohorts c on c.id = g.cohort_id
  where av.week_start_date = wk and av.is_available = false
    and exists (select 1 from public.class_sessions cs where cs.session_date = wk and cs.curriculum = left(c.name, 6))
  on conflict (group_id, week_start_date) do nothing;

  select exists (select 1 from public.coverage_requests where week_start_date = wk and status = 'open') into has_open;

  if has_open then
    -- 收件人:本周至少有一个组标了 available 的志愿者(+ 可选课程过滤)
    insert into public.notifications (recipient_id, type, title, body)
    select p.id, 'coverage_request', 'Coverage needed',
           'Some groups need coverage for the week of ' || to_char(wk, 'YYYY-MM-DD') || '. Can you help?'
    from public.profiles p
    where p.role = 'volunteer'
      and exists (
        select 1 from public.availability av
        where av.volunteer_id = p.id and av.week_start_date = wk and av.is_available = true
      )
      and (p_curriculum is null or exists (
        select 1 from public.assignments a
        join public.groups g on g.id = a.group_id
        join public.cohorts c on c.id = g.cohort_id
        where a.volunteer_id = p.id and c.name like p_curriculum || '%'
      ));

    if p_send_email then
      select decrypted_secret into app_url from vault.decrypted_secrets where name = 'app_url';

      select coalesce(string_agg('<li>' || c.name || ' — ' || g.name || '</li>', '' order by c.name, g.name), '')
        into open_html
      from public.coverage_requests cr
      join public.groups g on g.id = cr.group_id
      join public.cohorts c on c.id = g.cohort_id
      where cr.week_start_date = wk and cr.status = 'open';

      select coalesce(jsonb_agg(jsonb_build_object(
               'to', u.email,
               'subject', 'APIIS — Coverage needed',
               'html', '<p>Hi ' || coalesce(p.full_name, '') || ',</p>'
                       || '<p>These groups need coverage for the week of <b>' || to_char(wk, 'YYYY-MM-DD') || '</b>. Can you help?</p>'
                       || '<ul>' || open_html || '</ul>'
                       || case when app_url is not null then '<p><a href="' || app_url || '">Open APIIS Volunteer APP to claim</a></p>' else '' end
             )), '[]'::jsonb)
        into email_batch
      from public.profiles p
      join auth.users u on u.id = p.id
      where p.role = 'volunteer' and u.email is not null
        and exists (
          select 1 from public.availability av
          where av.volunteer_id = p.id and av.week_start_date = wk and av.is_available = true
        )
        and (p_curriculum is null or exists (
          select 1 from public.assignments a
          join public.groups g on g.id = a.group_id
          join public.cohorts c on c.id = g.cohort_id
          where a.volunteer_id = p.id and c.name like p_curriculum || '%'
        ));
      perform public.app_send_email_batch(email_batch);
    end if;
  end if;

  select count(*) into n from public.coverage_requests where week_start_date = wk and status = 'open';
  return n;
end;
$$;

-- ===== 20260701140000_assignment_history.sql =====
-- 分配历史(审计):每周三清理 manual / coverage 分配前,先归档一份快照,便于事后追溯
-- 「过去某周,某组是谁被管理员指派 / 谁在补位」。快照存文本(组名/班级/姓名/邮箱),
-- 即使日后删组/删人也可读。原负责人(import)是永久的,不需归档。
create table if not exists public.assignment_history (
  id              uuid primary key default gen_random_uuid(),
  week_start_date date not null,           -- 该分配所属的周(周一日期)
  source          text not null,           -- 'manual' 管理员指派 · 'coverage' 补位
  group_id        uuid,
  group_name      text,
  class_name      text,
  volunteer_id    uuid,
  volunteer_name  text,
  volunteer_email text,
  archived_at     timestamptz not null default now()
);
create index if not exists assignment_history_week_idx on public.assignment_history (week_start_date);

alter table public.assignment_history enable row level security;
drop policy if exists "ah_admin_select" on public.assignment_history;
create policy "ah_admin_select" on public.assignment_history
  for select to authenticated using (public.is_admin());
grant select on public.assignment_history to authenticated;

-- 每周三清 manual：先归档(周次 = 本周周一),再删
create or replace function public.clear_manual_assignments()
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  n  integer := 0;
  wk date := date_trunc('week', now())::date;  -- 本周周一
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception '只有管理员可手动运行';
  end if;

  insert into public.assignment_history
    (week_start_date, source, group_id, group_name, class_name, volunteer_id, volunteer_name, volunteer_email)
  select wk, 'manual', g.id, g.name, c.name, a.volunteer_id, p.full_name, u.email
  from public.assignments a
  join public.groups   g on g.id = a.group_id
  join public.cohorts  c on c.id = g.cohort_id
  left join public.profiles p on p.id = a.volunteer_id
  left join auth.users      u on u.id = a.volunteer_id
  where a.source = 'manual';

  delete from public.assignments where source = 'manual';
  get diagnostics n = row_count;
  return n;
end;
$$;
grant execute on function public.clear_manual_assignments() to authenticated;
revoke execute on function public.clear_manual_assignments() from public, anon;

-- 每周三清过期 coverage：先归档(周次 = coverage_week 即被补的那一周),再删
create or replace function public.expire_coverage_assignments()
returns integer
language plpgsql security definer set search_path = ''
as $$
declare n integer := 0;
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
  where a.coverage_week is not null and a.coverage_week < current_date;

  delete from public.assignments
  where coverage_week is not null and coverage_week < current_date;
  get diagnostics n = row_count;
  return n;
end;
$$;
grant execute on function public.expire_coverage_assignments() to authenticated;

-- ===== 20260702100000_reopen_coverage.sql =====
-- 管理员「重新放出」补位:认领人来不了时,释放其补位分配并把请求改回 open。
-- 于是它重新出现在站内 "Coverage needed" 卡片,别人可再认领(不发邮件)。
create or replace function public.admin_reopen_coverage(p_request_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare req public.coverage_requests;
begin
  if not public.is_admin() then
    raise exception 'Admins only';
  end if;

  select * into req from public.coverage_requests where id = p_request_id for update;
  if not found then
    raise exception 'Coverage request not found';
  end if;

  -- 释放原认领人的临时补位分配(该组、该周、该人)
  if req.covered_by is not null then
    delete from public.assignments
    where group_id = req.group_id
      and volunteer_id = req.covered_by
      and coverage_week = req.week_start_date;
  end if;

  -- 请求改回 open
  update public.coverage_requests
    set status = 'open', covered_by = null
    where id = p_request_id;
end;
$$;
grant execute on function public.admin_reopen_coverage(uuid) to authenticated;

-- ===== 20260702110000_reopen_coverage_notify.sql =====
-- Re-open 补位时:除了释放认领人 + 改回 open,再主动发一条「站内通知」(不发邮件)
-- 给本周标了 available 的志愿者,提醒该组重新需要补位。
-- 用 'general' 类型(会显示在通知列表 + 计入红点;'coverage_request' 类型被隐藏了,故不用它)。
create or replace function public.admin_reopen_coverage(p_request_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  req       public.coverage_requests;
  grp_name  text;
  cls_name  text;
  sess_date date;
begin
  if not public.is_admin() then
    raise exception 'Admins only';
  end if;

  select * into req from public.coverage_requests where id = p_request_id for update;
  if not found then
    raise exception 'Coverage request not found';
  end if;

  -- 释放原认领人的临时补位分配
  if req.covered_by is not null then
    delete from public.assignments
    where group_id = req.group_id
      and volunteer_id = req.covered_by
      and coverage_week = req.week_start_date;
  end if;

  -- 请求改回 open
  update public.coverage_requests
    set status = 'open', covered_by = null
    where id = p_request_id;

  -- 组名 / 班名 / 实际上课日(周二班 = 周一 +1)
  select g.name, c.name into grp_name, cls_name
  from public.groups g
  join public.cohorts c on c.id = g.cohort_id
  where g.id = req.group_id;
  sess_date := req.week_start_date + case when cls_name ilike '%tuesday%' then 1 else 0 end;

  -- 主动站内通知本周 available 的志愿者(不发邮件)
  insert into public.notifications (recipient_id, type, title, body)
  select p.id, 'general', 'Coverage needed again',
         coalesce(grp_name, 'A group') || ' · ' || coalesce(cls_name, '')
         || ' needs coverage on ' || to_char(sess_date, 'YYYY-MM-DD')
         || '. Open APIIS Volunteer to claim.'
  from public.profiles p
  where p.role = 'volunteer'
    and exists (
      select 1 from public.availability av
      where av.volunteer_id = p.id
        and av.week_start_date = req.week_start_date
        and av.is_available = true
    );
end;
$$;
grant execute on function public.admin_reopen_coverage(uuid) to authenticated;


-- ===== 20261207090000_students_group_nullable.sql =====
-- 允许学员没有组别:group_id 为空 = 已 drop。
-- 学员行与其历史出勤(attendance_records 自带 group_id)全部保留,报表按出勤记录补回显示为 "Dropped"。
-- 空组别的学员不属于任何组 → 志愿者端(get_group_students / RLS)自然看不到。
alter table public.students alter column group_id drop not null;


-- ===== 20261207100000_batch8_archive_batch6.sql =====
-- Batch 8 上线 + Batch 6 毕业归档
-- 1) Batch 6(MMin 6P / 6L)改为「归档」而不是删除:
--    删除班级会经 on delete cascade 连带删掉组 → 学生 → 出勤记录 / 补位记录,
--    志愿者的 Sessions attended / Coverage given 都由这些记录统计,会一起丢失。
--    归档只做:is_active = false(前端默认隐藏,Admin 班级筛选里仍可选「(archived)」查看历史),
--    并清掉这些组的志愿者分配(不再出现在志愿者首页、不再参与可用性/补位提醒)。
--    出勤记录、学生、补位记录全部保留。
-- 2) 新建 Batch 8 三个班级:8P 接 6P 时段(周一早),8LA / 8LB 同时接 6L 时段(周二晚)。
--    小组不预建:导入学生 CSV 时按 Group N 自动创建(前端确认)。
-- 3) class_sessions 加入 MMin 8 日历(2027-02-01 起 week 0~66),提醒按它跳过 break。

-- 1) 归档 Batch 6
update public.cohorts set is_active = false where name like 'MMin 6%';

delete from public.assignments a
using public.groups g, public.cohorts c
where a.group_id = g.id and g.cohort_id = c.id and c.is_active = false;

delete from public.group_check_marks m
using public.groups g, public.cohorts c
where m.group_id = g.id and g.cohort_id = c.id and c.is_active = false;

-- 未被认领的补位请求无统计意义,清掉;已认领(covered)的保留,计入 Coverage given
delete from public.coverage_requests r
using public.groups g, public.cohorts c
where r.group_id = g.id and g.cohort_id = c.id and c.is_active = false and r.status = 'open';

-- 2) Batch 8 班级(固定 id,便于重复执行)
insert into public.cohorts (id, name, is_active) values
  ('00000000-0000-0000-0000-0000000080a0', 'MMin 8P Monday Morning', true),
  ('00000000-0000-0000-0000-0000000080b0', 'MMin 8LA Tuesday Night', true),
  ('00000000-0000-0000-0000-0000000080c0', 'MMin 8LB Tuesday Night', true)
on conflict (id) do nothing;

-- 3) MMin 8 课程日历(周一锚点;周二班实际上课日 = 周一 + 1)
insert into public.class_sessions (curriculum, week, session_date) values
  ('MMin 8', 0, '2027-02-01'),
  ('MMin 8', 1, '2027-02-08'),
  ('MMin 8', 2, '2027-02-15'),
  ('MMin 8', 3, '2027-02-22'),
  ('MMin 8', 4, '2027-03-01'),
  ('MMin 8', 5, '2027-03-08'),
  ('MMin 8', 6, '2027-03-15'),
  ('MMin 8', 7, '2027-03-22'),
  ('MMin 8', 8, '2027-03-29'),
  ('MMin 8', 9, '2027-04-12'),
  ('MMin 8', 10, '2027-04-19'),
  ('MMin 8', 11, '2027-04-26'),
  ('MMin 8', 12, '2027-05-03'),
  ('MMin 8', 13, '2027-05-10'),
  ('MMin 8', 14, '2027-05-17'),
  ('MMin 8', 15, '2027-05-24'),
  ('MMin 8', 16, '2027-05-31'),
  ('MMin 8', 17, '2027-06-07'),
  ('MMin 8', 18, '2027-06-21'),
  ('MMin 8', 19, '2027-06-28'),
  ('MMin 8', 20, '2027-07-05'),
  ('MMin 8', 21, '2027-07-12'),
  ('MMin 8', 22, '2027-07-19'),
  ('MMin 8', 23, '2027-07-26'),
  ('MMin 8', 24, '2027-08-02'),
  ('MMin 8', 25, '2027-08-09'),
  ('MMin 8', 26, '2027-08-16'),
  ('MMin 8', 27, '2027-08-23'),
  ('MMin 8', 28, '2027-08-30'),
  ('MMin 8', 29, '2027-09-06'),
  ('MMin 8', 30, '2027-09-20'),
  ('MMin 8', 31, '2027-09-27'),
  ('MMin 8', 32, '2027-10-04'),
  ('MMin 8', 33, '2027-10-11'),
  ('MMin 8', 34, '2027-10-18'),
  ('MMin 8', 35, '2028-02-07'),
  ('MMin 8', 36, '2028-02-14'),
  ('MMin 8', 37, '2028-02-21'),
  ('MMin 8', 38, '2028-02-28'),
  ('MMin 8', 39, '2028-03-06'),
  ('MMin 8', 40, '2028-03-13'),
  ('MMin 8', 41, '2028-03-20'),
  ('MMin 8', 42, '2028-03-27'),
  ('MMin 8', 43, '2028-04-17'),
  ('MMin 8', 44, '2028-04-24'),
  ('MMin 8', 45, '2028-05-01'),
  ('MMin 8', 46, '2028-05-08'),
  ('MMin 8', 47, '2028-05-15'),
  ('MMin 8', 48, '2028-05-22'),
  ('MMin 8', 49, '2028-05-29'),
  ('MMin 8', 50, '2028-06-05'),
  ('MMin 8', 51, '2028-06-26'),
  ('MMin 8', 52, '2028-07-03'),
  ('MMin 8', 53, '2028-07-10'),
  ('MMin 8', 54, '2028-07-17'),
  ('MMin 8', 55, '2028-07-24'),
  ('MMin 8', 56, '2028-07-31'),
  ('MMin 8', 57, '2028-08-07'),
  ('MMin 8', 58, '2028-08-14'),
  ('MMin 8', 59, '2028-08-21'),
  ('MMin 8', 60, '2028-08-28'),
  ('MMin 8', 61, '2028-09-18'),
  ('MMin 8', 62, '2028-09-25'),
  ('MMin 8', 63, '2028-10-02'),
  ('MMin 8', 64, '2028-10-09'),
  ('MMin 8', 65, '2028-10-16'),
  ('MMin 8', 66, '2028-10-23')
on conflict do nothing;


-- ===== 20261207110000_attendance_volunteer_index.sql =====
-- Volunteers 页的 Sessions attended / Last active 按志愿者统计出勤记录(admin_volunteer_activity),
-- 之前 attendance_records 没有 volunteer_id 索引 → 每个志愿者全表扫描;数据逐届累积后会变慢。
create index if not exists idx_attendance_volunteer
  on public.attendance_records (volunteer_id, session_date);


-- ===== 20261207120000_hide_unused_groups.sql =====
-- 小组「隐藏」:groups.is_active = false。
-- 用途:学期重新分组后,不再使用的空组(如 Batch 7 Sem 3:7L 只用 Group 1–57、7P 只用 Group 1–18)。
-- 为什么不能直接删:出勤记录挂在「记录当时的组」上,删组会经 on delete cascade 连带删掉
-- 这些组过去的出勤 / 补位记录(学员历史 + 志愿者 Sessions attended / Coverage given 都会少)。
-- 所以:有任何历史的 → 隐藏;完全没有历史的 → 直接删除。
alter table public.groups add column if not exists is_active boolean not null default true;

-- 1) 隐藏 Batch 7 Sem 3 多出来的组:7L Group 58+、7P Group 19+(且确实已没有学员)
update public.groups g
set is_active = false
from public.cohorts c
where g.cohort_id = c.id
  and g.name ~ '^Group [0-9]+$'
  and (
    (c.name like 'MMin 7L%' and substring(g.name from 7)::int > 57) or
    (c.name like 'MMin 7P%' and substring(g.name from 7)::int > 18)
  )
  and not exists (select 1 from public.students s where s.group_id = g.id);

-- 2) 清掉隐藏组上的固定分配(志愿者首页不再显示、不再收到这些组的可用性提醒);补位分配不动
delete from public.assignments a
using public.groups g
where a.group_id = g.id and g.is_active = false and a.coverage_week is null;

-- 3) 隐藏组里完全没有历史(无学员 / 出勤 / 补位记录)的,直接删除
delete from public.groups g
where g.is_active = false
  and not exists (select 1 from public.students s where s.group_id = g.id)
  and not exists (select 1 from public.attendance_records ar where ar.group_id = g.id)
  and not exists (select 1 from public.coverage_requests cr where cr.group_id = g.id)
  and not exists (select 1 from public.assignments a where a.group_id = g.id);


-- ===== 20261207130000_security_hardening.sql =====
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

-- ===== 20261207140000_email_via_google.sql =====
-- 邮件改走 Google Workspace(itsupport@apiis.org 的 Gmail,经 Apps Script Web App 转发)
--   · Resend 免费版每天只能发 100 封;Workspace 账号每天可发给 1,500 位外部收件人(MailApp 配额)。
--   · Vault 里有 google_mailer_url + google_mailer_secret → 走 Google;
--     没有 → 照旧走 Resend(先跑这个迁移、后配 Google,中间不会断)。
--   · 函数签名不变,run_weekly_availability_check / run_summarize_coverage 无需改动。
--   · Apps Script 源码与部署步骤:supabase/google_mailer.gs、supabase/email_setup.sql。

create or replace function public.app_send_email_batch(p_emails jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  g_url      text;
  g_secret   text;
  api_key    text;
  from_email text;
  total      int;
  i          int := 0;
  chunk      jsonb;
begin
  if p_emails is null or jsonb_typeof(p_emails) <> 'array' then return; end if;
  total := jsonb_array_length(p_emails);
  if total = 0 then return; end if;

  select decrypted_secret into g_url    from vault.decrypted_secrets where name = 'google_mailer_url';
  select decrypted_secret into g_secret from vault.decrypted_secrets where name = 'google_mailer_secret';
  if g_url is null or g_secret is null then
    g_url := null;
    select decrypted_secret into api_key    from vault.decrypted_secrets where name = 'resend_api_key';
    select decrypted_secret into from_email from vault.decrypted_secrets where name = 'resend_from_email';
    if api_key is null or from_email is null then
      return; -- 两种发信方式都没配置 → 跳过发信
    end if;
  end if;

  -- 每 100 封一个请求(Apps Script 单次执行最长 6 分钟;Resend batch 上限也是 100)
  while i < total loop
    select jsonb_agg(jsonb_build_object('to', q.value->>'to',
                                        'subject', q.value->>'subject',
                                        'html', q.value->>'html') order by q.ordinality)
      into chunk
    from jsonb_array_elements(p_emails) with ordinality as q(value, ordinality)
    where q.ordinality > i and q.ordinality <= i + 100
      and nullif(btrim(q.value->>'to'), '') is not null;

    if chunk is not null then
      if g_url is not null then
        perform net.http_post(
          url                  := g_url,
          body                 := jsonb_build_object('secret', g_secret, 'emails', chunk),
          headers              := jsonb_build_object('Content-Type', 'application/json'),
          timeout_milliseconds := 300000  -- 逐封发送要几十秒;默认 5 秒会过早断开
        );
      else
        perform net.http_post(
          url     := 'https://api.resend.com/emails/batch',
          headers := jsonb_build_object('Authorization', 'Bearer ' || api_key, 'Content-Type', 'application/json'),
          body    := (select jsonb_agg(e.v || jsonb_build_object('from', from_email))
                        from jsonb_array_elements(chunk) as e(v))
        );
      end if;
    end if;
    i := i + 100;
  end loop;
end;
$$;

-- 单封 = 只有一封的批量(发信方式只在一处选择)
create or replace function public.app_send_email(p_to text, p_subject text, p_html text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if p_to is null then return; end if;
  perform public.app_send_email_batch(
    jsonb_build_array(jsonb_build_object('to', p_to, 'subject', p_subject, 'html', p_html)));
end;
$$;

revoke execute on function public.app_send_email_batch(jsonb) from public, anon, authenticated;
revoke execute on function public.app_send_email(text, text, text) from public, anon, authenticated;

-- ===== 20261207150000_keep_alive.sql =====
-- 免费版 Supabase:连续约 7 天没有用户数据库活动就会暂停项目(放长假时最容易发生),
-- 暂停后网站读不到数据、定时提醒也不会发。这里每 12 小时做两件事:
--   ① 写一行心跳(真实的数据库写入);
--   ② 用 anon key 经公开 API 读一次(与真实用户访问走同一条路)。
-- Google Apps Script(supabase/google_mailer.gs)里还有一个从外部发起的定时访问,双保险。
-- ② 需要 Vault 里有 project_url 与 project_anon_key(见文件末尾);没有则只做 ①。

create table if not exists public.keep_alive (
  id        smallint primary key default 1 check (id = 1),
  pinged_at timestamptz not null default now()
);
alter table public.keep_alive enable row level security; -- 不建任何 policy:前端 / 匿名都读写不到
revoke all on table public.keep_alive from anon, authenticated;

create or replace function public.keep_alive_ping()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  base_url text;
  anon_key text;
begin
  insert into public.keep_alive (id, pinged_at) values (1, now())
  on conflict (id) do update set pinged_at = excluded.pinged_at;

  select decrypted_secret into base_url from vault.decrypted_secrets where name = 'project_url';
  select decrypted_secret into anon_key from vault.decrypted_secrets where name = 'project_anon_key';
  if base_url is not null and anon_key is not null then
    perform net.http_get(
      url     := base_url || '/rest/v1/class_sessions?select=session_date&limit=1',
      headers := jsonb_build_object('apikey', anon_key, 'Authorization', 'Bearer ' || anon_key)
    );
  end if;
end;
$$;
-- 只由 pg_cron(postgres)调用,不给前端
revoke execute on function public.keep_alive_ping() from public, anon, authenticated;

-- 每 12 小时一次(UTC 00:17 / 12:17)。pg_cron 1.6 同名任务会被覆盖,可重复执行;
-- 全新安装还没启用 pg_cron 时跳过(到 pg_cron_setup.sql 再建)。
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('keep-alive', '17 */12 * * *', 'select public.keep_alive_ping()');
  end if;
end $$;

-- 一次性:把项目地址与 anon key(公开 key,前端本来就带着,不是密码)存进 Vault:
--   select vault.create_secret('https://<project-ref>.supabase.co', 'project_url', 'Project API URL (keep-alive)');
--   select vault.create_secret('<anon key>', 'project_anon_key', 'Public anon key (keep-alive)');
-- 检查:select pinged_at from public.keep_alive;
--       select status_code, created from net._http_response order by created desc limit 5;

-- ===== 20261207160000_mailer_hardening.sql =====
-- 发信 / 保活容错(20261207140000 / 20261207150000 的补丁):
--  ① 从 Vault 读出的 Google 网址 / 共享密钥 / 项目网址 / anon key 去掉粘贴时误带的空格、换行和 < >
--     (这些值本身不会含这些字符)。Resend 的发件人(本身就带 < >)不做处理。
--  ② 发信 / 保活的 HTTP 请求出错(比如网址填错)只记 WARNING、不抛错:
--     每周提醒任务里同一事务的站内通知、补位请求照常生成,不会被发信问题连累整体回滚。

create or replace function public.app_send_email_batch(p_emails jsonb)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  g_url      text;
  g_secret   text;
  api_key    text;
  from_email text;
  total      int;
  i          int := 0;
  chunk      jsonb;
begin
  if p_emails is null or jsonb_typeof(p_emails) <> 'array' then return; end if;
  total := jsonb_array_length(p_emails);
  if total = 0 then return; end if;

  select nullif(regexp_replace(decrypted_secret, '[\s<>]', '', 'g'), '') into g_url
    from vault.decrypted_secrets where name = 'google_mailer_url';
  select nullif(regexp_replace(decrypted_secret, '[\s<>]', '', 'g'), '') into g_secret
    from vault.decrypted_secrets where name = 'google_mailer_secret';
  if g_url is null or g_secret is null then
    g_url := null;
    select decrypted_secret into api_key    from vault.decrypted_secrets where name = 'resend_api_key';
    select decrypted_secret into from_email from vault.decrypted_secrets where name = 'resend_from_email';
    if api_key is null or from_email is null then
      return; -- 两种发信方式都没配置 → 跳过发信
    end if;
  end if;

  -- 每 100 封一个请求(Apps Script 单次执行最长 6 分钟;Resend batch 上限也是 100)
  while i < total loop
    select jsonb_agg(jsonb_build_object('to', q.value->>'to',
                                        'subject', q.value->>'subject',
                                        'html', q.value->>'html') order by q.ordinality)
      into chunk
    from jsonb_array_elements(p_emails) with ordinality as q(value, ordinality)
    where q.ordinality > i and q.ordinality <= i + 100
      and nullif(btrim(q.value->>'to'), '') is not null;

    if chunk is not null then
      begin
        if g_url is not null then
          perform net.http_post(
            url                  := g_url,
            body                 := jsonb_build_object('secret', g_secret, 'emails', chunk),
            headers              := jsonb_build_object('Content-Type', 'application/json'),
            timeout_milliseconds := 300000  -- 逐封发送要几十秒;默认 5 秒会过早断开
          );
        else
          perform net.http_post(
            url     := 'https://api.resend.com/emails/batch',
            headers := jsonb_build_object('Authorization', 'Bearer ' || api_key, 'Content-Type', 'application/json'),
            body    := (select jsonb_agg(e.v || jsonb_build_object('from', from_email))
                          from jsonb_array_elements(chunk) as e(v))
          );
        end if;
      exception when others then
        raise warning 'app_send_email_batch: % request failed: %',
          case when g_url is not null then 'Google' else 'Resend' end, sqlerrm;
      end;
    end if;
    i := i + 100;
  end loop;
end;
$$;

create or replace function public.keep_alive_ping()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  base_url text;
  anon_key text;
begin
  insert into public.keep_alive (id, pinged_at) values (1, now())
  on conflict (id) do update set pinged_at = excluded.pinged_at;

  select nullif(regexp_replace(decrypted_secret, '[\s<>]', '', 'g'), '') into base_url
    from vault.decrypted_secrets where name = 'project_url';
  select nullif(regexp_replace(decrypted_secret, '[\s<>]', '', 'g'), '') into anon_key
    from vault.decrypted_secrets where name = 'project_anon_key';
  if base_url is not null and anon_key is not null then
    begin
      perform net.http_get(
        url     := rtrim(base_url, '/') || '/rest/v1/class_sessions?select=session_date&limit=1',
        headers := jsonb_build_object('apikey', anon_key, 'Authorization', 'Bearer ' || anon_key)
      );
    exception when others then
      raise warning 'keep_alive_ping: request failed: %', sqlerrm; -- 心跳已写入,照样算数据库活动
    end;
  end if;
end;
$$;

revoke execute on function public.app_send_email_batch(jsonb) from public, anon, authenticated;
revoke execute on function public.keep_alive_ping() from public, anon, authenticated;

-- ===== 20261207170000_reminders_optout_one_day.sql =====
-- 提醒改版(发信额度不再紧张后):
--  1. 可用性询问合并到同一天:每周四 20:00(UTC+8)每人一封,列出他所有「下周有课」的常驻组
--     (按每个组自己的课程判断有没有课,一门放假时只列另一门的组)。原来按课程分周四 / 周五两天发。
--  2. 邮件写明截止时间:可用性写回复截止;补位邮件给每个组写上课日和认领截止。
--  3. 改成「来不了才回复」:不回复 = 能来(补位只由「Can't make it」(is_available = false)触发,逻辑本来如此)。
--  4. 回复截止从周六 22:59 提前到周六 12:00;补位征集从周六 23:00 提前到周六 13:00。
--  5. 补位邮件收件人:所有在读班级里有常驻组的志愿者,只排除「需要补位的组」的原负责人。
--     (原来只发给本周回复过 Yes 的人。)
-- 前端对应改动:src/lib/deadlines.ts(周六 12:00)、availability-actions.tsx(来不了才回复)、scheduling-admin.tsx。

-- 邮件里的文字转义(姓名、班级 / 组名)
create or replace function public.html_escape(p text)
returns text
language sql immutable set search_path = ''
as $$
  select replace(replace(replace(replace(coalesce(p, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;')
$$;

-- 补位认领截止(UTC+8 墙上时间)。与 src/lib/deadlines.ts 的 coverageDeadline 保持一致;认不出班级返回 null。
create or replace function public.coverage_claim_deadline(p_week date, p_class_name text)
returns timestamptz
language sql stable set search_path = ''
as $$
  select (case upper(substring(p_class_name from '(?i)MMin\s*(6P|6L|7P|7L|8P|8LA|8LB)\M'))
            when '6P'  then (p_week - 1) + time '22:00'  -- 周日 22:00
            when '8P'  then (p_week - 1) + time '22:00'
            when '6L'  then (p_week + 1) + time '14:00'  -- 周二 14:00
            when '8LA' then (p_week + 1) + time '14:00'
            when '8LB' then (p_week + 1) + time '14:00'
            when '7L'  then p_week + time '14:00'        -- 周一 14:00
            when '7P'  then p_week + time '22:00'        -- 周一 22:00
          end) at time zone 'Asia/Singapore'
$$;

-- 某周要问的(志愿者, 组):常驻分配(非补位)+ 在读班级 / 未隐藏的组 + 该组课程那周确实有课
create or replace function public.availability_targets(p_week date, p_curriculum text)
returns table (volunteer_id uuid, group_id uuid, class_name text, group_name text)
language sql stable set search_path = ''
as $$
  select distinct a.volunteer_id, a.group_id, c.name, g.name
  from public.assignments a
  join public.groups g   on g.id = a.group_id and g.is_active
  join public.cohorts c  on c.id = g.cohort_id and c.is_active
  join public.profiles p on p.id = a.volunteer_id and p.role = 'volunteer'
  where a.coverage_week is null
    and (p_curriculum is null or c.name like p_curriculum || '%')
    and exists (select 1 from public.class_sessions cs
                where cs.session_date = p_week and cs.curriculum = substring(c.name from '^MMin \d+'))
$$;

-- 补位邮件收件人:在读班级里有常驻组的志愿者,排除「这周需要补位的组」的原负责人(他们这周来不了)
create or replace function public.coverage_recipients(p_week date, p_curriculum text)
returns table (volunteer_id uuid)
language sql stable set search_path = ''
as $$
  select distinct a.volunteer_id
  from public.assignments a
  join public.groups g   on g.id = a.group_id and g.is_active
  join public.cohorts c  on c.id = g.cohort_id and c.is_active
  join public.profiles p on p.id = a.volunteer_id and p.role = 'volunteer'
  where a.coverage_week is null
    and (p_curriculum is null or c.name like p_curriculum || '%')
    and not exists (
      select 1
      from public.assignments a2
      join public.coverage_requests cr on cr.group_id = a2.group_id and cr.week_start_date = p_week
      where a2.volunteer_id = a.volunteer_id and a2.coverage_week is null
    )
$$;

revoke execute on function public.html_escape(text) from public, anon, authenticated;
revoke execute on function public.coverage_claim_deadline(date, text) from public, anon, authenticated;
revoke execute on function public.availability_targets(date, text) from public, anon, authenticated;
revoke execute on function public.coverage_recipients(date, text) from public, anon, authenticated;

-- ===== 可用性询问(每周四 20:00 UTC+8,全部课程一起) =====
create or replace function public.run_weekly_availability_check(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk          date := public.next_week_monday();
  due_label   text;
  s           public.app_settings;
  n           integer := 0;
  app_url     text;
  email_batch jsonb;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception 'Admins only';
  end if;
  select * into s from public.app_settings where id;
  if s.reminders_enabled is distinct from true then return 0; end if;
  if not exists (
    select 1 from public.class_sessions
    where session_date = wk and (p_curriculum is null or curriculum = p_curriculum)
  ) then
    return 0;
  end if;
  -- 回复截止:该周前的周六 12:00(UTC+8),与前端 availabilityDeadline 一致
  due_label := to_char((wk - 2) + time '12:00', 'Dy MM-DD HH24:MI');

  -- 占位行(is_available = null = 没回复 = 能来);管理员页据此统计
  insert into public.availability (volunteer_id, group_id, week_start_date, is_available)
  select t.volunteer_id, t.group_id, wk, null::boolean
  from public.availability_targets(wk, p_curriculum) t
  on conflict (volunteer_id, group_id, week_start_date) do nothing;

  -- 站内通知(正文里第一个 YYYY-MM-DD 必须是那一周的周一:通知页据此显示按钮)
  insert into public.notifications (recipient_id, type, title, body)
  select v.volunteer_id, 'weekly_check', 'Next week''s sessions',
         'You''re scheduled to supervise your groups during the week of ' || to_char(wk, 'YYYY-MM-DD')
         || '. No reply needed if you can make it. If you can''t, tap "Can''t make it" below by '
         || due_label || '.'
  from (select distinct t.volunteer_id from public.availability_targets(wk, p_curriculum) t) v;
  get diagnostics n = row_count;

  if p_send_email then
    select rtrim(regexp_replace(decrypted_secret, '[\s<>]', '', 'g'), '/') into app_url
      from vault.decrypted_secrets where name = 'app_url';
    select coalesce(jsonb_agg(jsonb_build_object(
             'to', u.email,
             'subject', 'APIIS — Next week''s sessions (reply only if you can''t make it)',
             'html', '<p>Hi ' || public.html_escape(p.full_name) || ',</p>'
                     || '<p>You''re scheduled to supervise these groups next week:</p>'
                     || '<ul>' || x.items || '</ul>'
                     || '<p><b>No reply needed if you can make it.</b><br>'
                     || 'If you can''t make it, open the app and tap <b>Can''t make it</b> for that group by <b>'
                     || due_label || '</b> (UTC+8), so we can find someone to cover it.</p>'
                     || case when app_url is not null
                             then '<p><a href="' || app_url || '/notifications">Open APIIS Volunteer App</a></p>'
                             else '' end
           )), '[]'::jsonb)
      into email_batch
    from (
      select t.volunteer_id,
             string_agg('<li>' || public.html_escape(t.class_name) || ' — ' || public.html_escape(t.group_name)
                        || ' · ' || to_char(wk + case when t.class_name ilike '%tuesday%' then 1 else 0 end, 'Dy MM-DD')
                        || '</li>', ''
                        order by t.class_name, coalesce(substring(t.group_name from '\d+')::int, 0), t.group_name) as items
      from public.availability_targets(wk, p_curriculum) t
      group by t.volunteer_id
    ) x
    join public.profiles p on p.id = x.volunteer_id
    join auth.users u on u.id = x.volunteer_id
    where u.email is not null;
    perform public.app_send_email_batch(email_batch);
  end if;

  return n;
end;
$$;

-- ===== 补位征集(每周六 13:00 UTC+8) =====
create or replace function public.run_summarize_coverage(
  p_send_email boolean default false,
  p_curriculum text default null
)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare
  wk          date := public.next_week_monday();
  open_count  integer := 0;
  app_url     text;
  email_batch jsonb;
  open_html   text;
  subj        text;
begin
  if (select auth.uid()) is not null and not public.is_admin() then
    raise exception 'Admins only';
  end if;
  if not exists (select 1 from public.class_sessions where session_date = wk) then
    return 0;
  end if;

  -- 缺口:原负责人点了「Can't make it」(is_available = false)的组 → 建补位(仅那周有课的组)。没回复 = 能来。
  insert into public.coverage_requests (group_id, week_start_date, reason, status)
  select distinct av.group_id, wk, 'Assigned volunteer unavailable', 'open'
  from public.availability av
  join public.groups g on g.id = av.group_id
  join public.cohorts c on c.id = g.cohort_id
  where av.week_start_date = wk and av.is_available = false
    and exists (select 1 from public.class_sessions cs
                where cs.session_date = wk and cs.curriculum = substring(c.name from '^MMin \d+'))
  on conflict (group_id, week_start_date) do nothing;

  select count(*) into open_count from public.coverage_requests where week_start_date = wk and status = 'open';
  if open_count = 0 then return 0; end if;

  insert into public.notifications (recipient_id, type, title, body)
  select r.volunteer_id, 'coverage_request', 'Coverage needed',
         'Some groups need coverage for the week of ' || to_char(wk, 'YYYY-MM-DD') || '. Can you help?'
  from public.coverage_recipients(wk, p_curriculum) r;

  if p_send_email then
    select rtrim(regexp_replace(decrypted_secret, '[\s<>]', '', 'g'), '/') into app_url
      from vault.decrypted_secrets where name = 'app_url';

    -- 每个缺人的组:班级 — 组 · 上课日 · 认领截止
    select string_agg('<li>' || public.html_escape(c.name) || ' — ' || public.html_escape(g.name)
                      || ' · ' || to_char(wk + case when c.name ilike '%tuesday%' then 1 else 0 end, 'Dy MM-DD')
                      || coalesce(' · claim by '
                                  || to_char(public.coverage_claim_deadline(wk, c.name) at time zone 'Asia/Singapore',
                                             'Dy MM-DD HH24:MI'), '')
                      || '</li>', ''
                      order by c.name, coalesce(substring(g.name from '\d+')::int, 0), g.name)
      into open_html
    from public.coverage_requests cr
    join public.groups g on g.id = cr.group_id
    join public.cohorts c on c.id = g.cohort_id
    where cr.week_start_date = wk and cr.status = 'open';

    subj := 'APIIS — ' || open_count
            || case when open_count = 1 then ' group needs' else ' groups need' end || ' coverage next week';

    select coalesce(jsonb_agg(jsonb_build_object(
             'to', u.email,
             'subject', subj,
             'html', '<p>Hi ' || public.html_escape(p.full_name) || ',</p>'
                     || '<p>These groups need a volunteer next week. Can you help?</p>'
                     || '<ul>' || open_html || '</ul>'
                     || '<p>Open the app and tap <b>I will cover</b>. First come, first served — '
                     || 'one group per person per week. Times are UTC+8.</p>'
                     || case when app_url is not null
                             then '<p><a href="' || app_url || '/notifications">Open APIIS Volunteer App to claim</a></p>'
                             else '' end
           )), '[]'::jsonb)
      into email_batch
    from public.coverage_recipients(wk, p_curriculum) r
    join public.profiles p on p.id = r.volunteer_id
    join auth.users u on u.id = r.volunteer_id
    where u.email is not null;
    perform public.app_send_email_batch(email_batch);
  end if;

  return open_count;
end;
$$;

-- ===== 定时任务:可用性合并到周四 20:00,补位提前到周六 13:00(UTC+8)=====
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    if exists (select 1 from cron.job where jobname = 'availability-mmin8') then
      perform cron.unschedule('availability-mmin8');
    end if;
    if exists (select 1 from cron.job where jobname = 'availability-mmin7') then
      perform cron.unschedule('availability-mmin7');
    end if;
    perform cron.schedule('availability-all', '0 12 * * 4', 'select public.run_weekly_availability_check(true, null)');
    perform cron.schedule('coverage-all', '0 5 * * 6', 'select public.run_summarize_coverage(true, null)');
  end if;
end $$;

-- ===== 20261208100000_drop_clear_assignments_rpc.sql =====
-- 移除网站上的「Clear group assignments」按钮,对应的 RPC 一并删除(网站用户再也无法一键清空分配)。
-- 以后需要清空(重传志愿者名单前)只在 Supabase SQL Editor 里手动执行:
--   truncate table public.assignments;
-- 会删除所有「志愿者 → Group」分配(含本周补位认领),不影响志愿者账号、学生、出席记录,不可撤销。
drop function if exists public.admin_clear_assignments();
