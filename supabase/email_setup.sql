-- Email 提醒配置 —— 在 SQL Editor 运行一次
--
-- ===== 推荐:Google Workspace 发信(每天 1,500 位外部收件人,免费)=====
-- 迁移 20261207140000_email_via_google.sql:Vault 里有下面两个密钥就走 Google,否则回退到 Resend。
--   1) 用发信账号(itsupport@…)打开 https://script.google.com 新建项目,代码全部换成 supabase/google_mailer.gs,
--      把 SUPABASE_ANON_KEY 换成项目的 anon key(公开 key)。
--   2) 函数选 setup → 运行 → 授权;执行日志里会打印 Secret(并显示 keep-alive: HTTP 200)。
--   3) 部署 → 新建部署 → 类型「Web 应用」,执行身份「我」,谁可以访问「任何人」→ 部署 → 复制以 /exec 结尾的网址。
--   4) 存进 Vault:
--        select vault.create_secret('https://script.google.com/macros/s/XXXX/exec', 'google_mailer_url', 'Apps Script web app URL');
--        select vault.create_secret('<setup 日志里的 Secret>', 'google_mailer_secret', 'Shared secret for the Apps Script mailer');
--   5) 测试(只发给自己):
--        select public.app_send_email('you@example.com', 'APIIS test (Google)', '<p>It works.</p>');
--      收件箱收到、Apps Script「执行」页显示 "Sent 1/1" 即成功。
--   改了 .gs 代码后:部署 → 管理部署 → 编辑 → 版本选「新版本」→ 部署(网址不变)。
--   想退回 Resend:删掉 google_mailer_url / google_mailer_secret 两个密钥即可。
--
-- ===== 备用:Resend(免费版每天只能发 100 封)=====
--
-- 前置：
--   1) 注册 https://resend.com，创建一个 API key（re_ 开头）。
--   2) 在 Resend 验证一个发件域名（生产用）；测试可用 onboarding@resend.dev 作为发件人。
--   3) 确保项目已启用 pg_net（迁移里会自动 create extension）。
--
-- 把密钥存入 Vault（不要放进普通表，app_settings 对所有登录用户可读）：

select vault.create_secret('re_xxxxxxxxxxxxxxxx', 'resend_api_key',    'Resend API key');
select vault.create_secret('APIIS Volunteers <noreply@yourdomain.com>', 'resend_from_email', 'Reminder sender');
-- 可选：邮件里「打开 App」的链接（部署后填真实地址）
select vault.create_secret('https://your-app.vercel.app', 'app_url', 'App URL used in email links');

-- 更新某个密钥（先查 id）：
--   select id, name from vault.secrets;
--   select vault.update_secret('<secret-id>', 're_new_key', 'resend_api_key', 'Resend API key');

-- 验证读取（应能看到 name；decrypted_secret 仅特权角色可见）：
--   select name from vault.decrypted_secrets;

-- 配置完成后：
--   * 每周 cron 会自动发邮件（pg_cron_setup.sql 里以 true 调用）。
--   * ⚠️ 不要用 run_weekly_availability_check(true) / run_summarize_coverage(true, …) 来「测试」：
--     它们会给所有被分配的真实志愿者发邮件（几百封）。
--   * 只想测试 Resend 是否配置好，给自己发一封即可（在 SQL Editor 以 postgres 身份运行）：
--       select public.app_send_email('you@example.com', 'APIIS test', '<p>It works.</p>');
--     然后在 Resend 后台 Emails 页看是否送达。
