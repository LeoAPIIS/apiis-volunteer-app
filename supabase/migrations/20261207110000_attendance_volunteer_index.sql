-- Volunteers 页的 Sessions attended / Last active 按志愿者统计出勤记录(admin_volunteer_activity),
-- 之前 attendance_records 没有 volunteer_id 索引 → 每个志愿者全表扫描;数据逐届累积后会变慢。
create index if not exists idx_attendance_volunteer
  on public.attendance_records (volunteer_id, session_date);
