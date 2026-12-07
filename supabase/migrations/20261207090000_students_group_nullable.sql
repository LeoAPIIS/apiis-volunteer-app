-- 允许学员没有组别:group_id 为空 = 已 drop。
-- 学员行与其历史出勤(attendance_records 自带 group_id)全部保留,报表按出勤记录补回显示为 "Dropped"。
-- 空组别的学员不属于任何组 → 志愿者端(get_group_students / RLS)自然看不到。
alter table public.students alter column group_id drop not null;
