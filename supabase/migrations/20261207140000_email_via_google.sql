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
