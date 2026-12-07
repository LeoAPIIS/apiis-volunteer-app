/**
 * APIIS Volunteers — 发信中转(Supabase → Gmail),部署在 itsupport@apiis.org 的 Google 账号里。
 *
 * Supabase 数据库(pg_net)把要发的邮件 POST 到这个 Web 应用,由本账号的 Gmail 逐封发出
 * (Google Workspace 账号每天可发给 1,500 位外部收件人)。每 12 小时还会访问一次 Supabase,
 * 防止免费项目因无人使用被暂停(数据库里也有同样的定时任务,双保险)。
 *
 * 一次性设置(详见 supabase/email_setup.sql):
 *   1. 把下面的 SUPABASE_ANON_KEY 换成项目的 anon key(公开 key,前端本来就带着,不是密码)。
 *   2. 顶部函数下拉框选 setup → 运行 → 按提示授权。执行日志里会打印 Secret。
 *   3. 部署 → 新建部署 → 类型「Web 应用」:执行身份「我」,谁可以访问「任何人」→ 部署 → 复制网址。
 *   4. 在 Supabase SQL Editor 把网址和 Secret 存进 Vault。
 * 以后改了代码:部署 → 管理部署 → 编辑(铅笔)→ 版本选「新版本」→ 部署(网址不变)。
 */

const SENDER_NAME = 'APIIS Volunteers';
const SUPABASE_URL = 'https://ndckmmhmygcxedzfwvfh.supabase.co';
const SUPABASE_ANON_KEY = 'PASTE_ANON_KEY_HERE';
const MAX_PER_REQUEST = 100; // 数据库每个请求最多 100 封

/** Supabase 调用入口。请求体:{ secret, emails: [{ to, subject, html }] } */
function doPost(e) {
  const secret = PropertiesService.getScriptProperties().getProperty('SHARED_SECRET');
  let req;
  try {
    req = JSON.parse((e && e.postData && e.postData.contents) || '');
  } catch (err) {
    return json_({ ok: false, error: 'bad request' });
  }
  if (!secret || !req || typeof req.secret !== 'string' || !safeEqual_(req.secret, secret)) {
    console.warn('Rejected a request with a wrong secret');
    return json_({ ok: false, error: 'unauthorized' });
  }
  const emails = Array.isArray(req.emails) ? req.emails : [];
  if (emails.length === 0 || emails.length > MAX_PER_REQUEST) {
    return json_({ ok: false, error: 'expected 1-' + MAX_PER_REQUEST + ' emails' });
  }

  let sent = 0;
  const failed = [];
  for (const m of emails) {
    const to = String((m && m.to) || '').trim();
    // 每封只发给一个地址:不能被拿来一次群发 / 抄送一堆人
    if (!/^[^\s@,;<>"]+@[^\s@,;<>"]+\.[^\s@,;<>"]+$/.test(to)) {
      failed.push(to + ' — invalid address');
      continue;
    }
    try {
      MailApp.sendEmail({
        to: to,
        subject: String((m && m.subject) || '').slice(0, 200),
        htmlBody: String((m && m.html) || ''),
        name: SENDER_NAME,
      });
      sent++;
    } catch (err) {
      failed.push(to + ' — ' + String(err).slice(0, 150));
    }
  }
  const left = MailApp.getRemainingDailyQuota();
  console.log('Sent ' + sent + '/' + emails.length + ', failed ' + failed.length + ', quota left today ' + left);
  if (failed.length > 0) alertOwner_(sent, failed, left);
  return json_({ ok: failed.length === 0, sent: sent, failed: failed.length, quotaLeft: left });
}

/** 一次性设置:生成共享密钥、建定时访问触发器、先访问一次 Supabase */
function setup() {
  const props = PropertiesService.getScriptProperties();
  let secret = props.getProperty('SHARED_SECRET');
  if (!secret) {
    secret = (Utilities.getUuid() + Utilities.getUuid()).replace(/-/g, '');
    props.setProperty('SHARED_SECRET', secret);
  }
  const hasTrigger = ScriptApp.getProjectTriggers().some(function (t) {
    return t.getHandlerFunction() === 'keepAlive';
  });
  if (!hasTrigger) ScriptApp.newTrigger('keepAlive').timeBased().everyHours(12).create();
  keepAlive();
  console.log('Secret (copy into Supabase): ' + secret);
  console.log('Email quota left today: ' + MailApp.getRemainingDailyQuota());
}

/** 每 12 小时从外部访问一次 Supabase(真实的 API 读请求),防止免费项目被暂停 */
function keepAlive() {
  if (SUPABASE_ANON_KEY.indexOf('PASTE') === 0) {
    console.warn('SUPABASE_ANON_KEY is not set — keep-alive skipped');
    return;
  }
  const res = UrlFetchApp.fetch(SUPABASE_URL + '/rest/v1/class_sessions?select=session_date&limit=1', {
    headers: { apikey: SUPABASE_ANON_KEY, Authorization: 'Bearer ' + SUPABASE_ANON_KEY },
    muteHttpExceptions: true,
  });
  console.log('Supabase keep-alive: HTTP ' + res.getResponseCode());
}

/** 有发送失败时给本账号发一封提醒(尽力而为;额度用完时这封也可能发不出,执行日志里仍有记录) */
function alertOwner_(sent, failed, left) {
  try {
    const items = failed
      .slice(0, 50)
      .map(function (f) {
        return '<li>' + escape_(f) + '</li>';
      })
      .join('');
    MailApp.sendEmail({
      to: Session.getEffectiveUser().getEmail(),
      subject: '[APIIS mailer] ' + failed.length + ' email(s) failed',
      htmlBody: '<p>Sent ' + sent + ', failed ' + failed.length + '. Quota left today: ' + left + '.</p><ul>' + items + '</ul>',
      name: SENDER_NAME,
    });
  } catch (err) {
    console.error('Could not send the failure alert: ' + err);
  }
}

function safeEqual_(a, b) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

function escape_(s) {
  return String(s).replace(/[&<>"]/g, function (c) {
    return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c];
  });
}

function json_(obj) {
  return ContentService.createTextOutput(JSON.stringify(obj)).setMimeType(ContentService.MimeType.JSON);
}
