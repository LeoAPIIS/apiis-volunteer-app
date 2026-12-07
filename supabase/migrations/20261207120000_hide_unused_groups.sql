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
