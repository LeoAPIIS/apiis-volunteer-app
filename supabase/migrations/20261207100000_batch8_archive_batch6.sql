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
