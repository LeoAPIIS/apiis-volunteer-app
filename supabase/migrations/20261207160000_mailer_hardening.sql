-- 发信 / 保活容错(20261207140000 / 20261207150000 的补丁):
--  ① 从 Vault 读出的 Google 网址 / 共享密钥 / 项目网址 / anon key 去掉粘贴时误带的空格、换行和 < >
--     (这些值本身不会含这些字符)。Resend 的发件人(本身就带 < >)不做处理。
--  ② 发信 / 保活的 HTTP 请求出错(比如网址填错)只记 WARNING、不抛错:
--     每周提醒任务里同一事务的站内通知、补位请求照常生成,不会被发信问题连累整体回滚。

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

  select nullif(regexp_replace(decrypted_secret, '[\s<>]', '', 'g'), '') into g_url
    from vault.decrypted_secrets where name = 'google_mailer_url';
  select nullif(regexp_replace(decrypted_secret, '[\s<>]', '', 'g'), '') into g_secret
    from vault.decrypted_secrets where name = 'google_mailer_secret';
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
      begin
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
      exception when others then
        raise warning 'app_send_email_batch: % request failed: %',
          case when g_url is not null then 'Google' else 'Resend' end, sqlerrm;
      end;
    end if;
    i := i + 100;
  end loop;
end;
$$;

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

  select nullif(regexp_replace(decrypted_secret, '[\s<>]', '', 'g'), '') into base_url
    from vault.decrypted_secrets where name = 'project_url';
  select nullif(regexp_replace(decrypted_secret, '[\s<>]', '', 'g'), '') into anon_key
    from vault.decrypted_secrets where name = 'project_anon_key';
  if base_url is not null and anon_key is not null then
    begin
      perform net.http_get(
        url     := rtrim(base_url, '/') || '/rest/v1/class_sessions?select=session_date&limit=1',
        headers := jsonb_build_object('apikey', anon_key, 'Authorization', 'Bearer ' || anon_key)
      );
    exception when others then
      raise warning 'keep_alive_ping: request failed: %', sqlerrm; -- 心跳已写入,照样算数据库活动
    end;
  end if;
end;
$$;

revoke execute on function public.app_send_email_batch(jsonb) from public, anon, authenticated;
revoke execute on function public.keep_alive_ping() from public, anon, authenticated;
