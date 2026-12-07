-- pg_cron 定时任务（在 Supabase SQL Editor 运行一次；时间为 UTC）
-- 依赖 20260620110000_per_curriculum_reminders 里的 run_*(boolean, text) 函数。
-- (20261207170000 起)发信走 Google,额度够用,不再按课程分天:
--   周四 20:00 UTC+8 可用性(全部课程一封;来不了才回复,截止周六 12:00)
--   周六 13:00 UTC+8 补位征集(发给除缺人组原负责人外的所有在读志愿者)

create extension if not exists pg_cron;

-- 幂等：取消所有同名旧任务（含早期的两个全量任务）
do $$
declare j text;
begin
  foreach j in array array[
    'weekly-availability-check', 'summarize-coverage',
    'availability-mmin6', 'availability-mmin7', 'availability-mmin8', 'coverage-mmin6', 'coverage-mmin7',
    'availability-all', 'coverage-all', 'expire-coverage'
  ] loop
    if exists (select 1 from cron.job where jobname = j) then perform cron.unschedule(j); end if;
  end loop;
end $$;

-- 可用性询问:全部课程一封(按每个组的课程判断下周有没有课);true = 同时发邮件
select cron.schedule('availability-all', '0 12 * * 4',    -- 周四 20:00 UTC+8
  $$ select public.run_weekly_availability_check(true, null); $$);

-- 补位征集:周六 13:00 UTC+8(「来不了」回复截止 12:00 之后),覆盖全部课程缺口,可跨课程认领
select cron.schedule('coverage-all', '0 5 * * 6',         -- 周六 13:00 UTC+8
  $$ select public.run_summarize_coverage(true, null); $$);

-- 每周三清除上周的临时补位分配（被补周一已过去的）
select cron.schedule('expire-coverage', '0 1 * * 3',      -- 周三 09:00 UTC+8
  $$ select public.expire_coverage_assignments(); $$);

-- 每周三清空「原负责志愿者到没到」的临时管理标记
select cron.schedule('clear-group-checkmarks', '0 1 * * 3',  -- 周三 09:00 UTC+8
  $$ select public.clear_group_check_marks(); $$);

-- 每周三清空「管理员手动指派」的分配(只留导入的原负责人)
select cron.schedule('clear-manual-assignments', '0 1 * * 3',  -- 周三 09:00 UTC+8
  $$ select public.clear_manual_assignments(); $$);

-- 每 12 小时保活(免费版连续约 7 天无活动会被暂停;函数见 20261207150000_keep_alive.sql)
select cron.schedule('keep-alive', '17 */12 * * *',      -- UTC 00:17 / 12:17
  $$ select public.keep_alive_ping(); $$);

-- 查看：select jobname, schedule, active from cron.job order by jobname;
-- 取消单个：select cron.unschedule('availability-mmin6');
