-- 移除网站上的「Clear group assignments」按钮,对应的 RPC 一并删除(网站用户再也无法一键清空分配)。
-- 以后需要清空(重传志愿者名单前)只在 Supabase SQL Editor 里手动执行:
--   truncate table public.assignments;
-- 会删除所有「志愿者 → Group」分配(含本周补位认领),不影响志愿者账号、学生、出席记录,不可撤销。
drop function if exists public.admin_clear_assignments();
