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
