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
