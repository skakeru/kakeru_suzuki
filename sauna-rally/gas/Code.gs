/**
 * Apps Script「スタンプラリー メール通知」
 * 5分ごとの時間トリガーで main() を動かし、Supabase の RPC から未通知の分を取ってメールを送る。
 *
 * - お問い合わせ通知（このファイル）：アプリのお問い合わせ（contacts）が届いたら support@ にメール。
 *   返信先は問い合わせた人なので、メールの「返信」でそのまま答えられる。
 *   support@ 宛てなので、毎朝7時の「お問い合わせ通知」（Slack #全社-お問い合わせ）にも載る。
 * - 当選通知：winners.gs（別PR）。main() から呼ぶ。
 *
 * スクリプトプロパティ（プロジェクトの設定 → スクリプト プロパティ）：
 *   GAS_TOKEN      Supabase の private.app_secrets（key='gas_token'）と同じ値（SQLエディタで select value from private.app_secrets where key = 'gas_token'）
 * Supabase の URL と公開キーは config.js と同じ公開用の値なので、下の SUPABASE に直接書いている。
 * 最初に setup() を1回実行すると、権限の許可と5分トリガーの作成をする。
 * コードの元は skakeru/kakeru_suzuki の sauna-rally/gas/（公開サイトには出さない）。
 */

const SUPABASE = {
  URL: 'https://honchcusqpeeqljikcxd.supabase.co',
  KEY: 'sb_publishable_WHuUGdA9HxnnV81VARxkeQ_lXBESJUH', // 公開キー（RLSで守る。config.js と同じ）
};

const NOTIFY = {
  SUPPORT_TO: 'support@hidane.ne.jp',
  SENDER_NAME: 'サウナスタンプラリー',
  ADMIN_URL: 'https://rally.hidane.ne.jp/admin.html#contact',
  CATEGORY: { stamp: 'スタンプ・記録', prize: '景品・応募', account: 'ログイン・アカウント・削除', facility: '施設の情報', other: 'その他' },
};

function main() {
  const lock = LockService.getScriptLock();
  if (!lock.tryLock(1000)) return; // 前の実行がまだ動いている
  try {
    notifyContacts_();
    if (typeof notifyWinners_ === 'function') notifyWinners_();
  } finally {
    lock.releaseLock();
  }
}

/** 初回に1回だけ手で実行：権限の許可と5分トリガーの作成 */
function setup() {
  const p = PropertiesService.getScriptProperties();
  if (!p.getProperty('GAS_TOKEN')) throw new Error('スクリプトプロパティ GAS_TOKEN を入れてください');
  ScriptApp.getProjectTriggers()
    .filter(function (t) { return t.getHandlerFunction() === 'main'; })
    .forEach(function (t) { ScriptApp.deleteTrigger(t); });
  ScriptApp.newTrigger('main').timeBased().everyMinutes(5).create();
  const r = rpc_('gas_contacts_pending', {});
  Logger.log('接続OK・未通知のお問い合わせ ' + r.items.length + ' 件。5分ごとのトリガーを作りました');
}

/**
 * Supabase の RPC を呼ぶ共通関数。p_token は自動で付ける。戻り値は JSON。
 * RPC が {ok:false} を返したら例外にする（トリガーの失敗通知メールで気づける）。
 */
function rpc_(name, params) {
  const p = PropertiesService.getScriptProperties();
  const url = SUPABASE.URL + '/rest/v1/rpc/' + name;
  const key = SUPABASE.KEY;
  const body = Object.assign({ p_token: p.getProperty('GAS_TOKEN') }, params || {});
  const res = UrlFetchApp.fetch(url, {
    method: 'post',
    contentType: 'application/json',
    headers: { apikey: key, Authorization: 'Bearer ' + key },
    payload: JSON.stringify(body),
    muteHttpExceptions: true,
  });
  const code = res.getResponseCode();
  const text = res.getContentText();
  if (code >= 300) throw new Error(name + ' が失敗しました（HTTP ' + code + '）: ' + text.slice(0, 300));
  const data = JSON.parse(text);
  if (data && data.ok === false) throw new Error(name + ' が失敗しました: ' + (data.code || text.slice(0, 300)));
  return data;
}

/** 新着お問い合わせを support@ にメールし、送れた分を通知済みにする */
function notifyContacts_() {
  const items = rpc_('gas_contacts_pending', {}).items || [];
  if (!items.length) return;
  const since = Math.floor(Date.now() / 1000) - 60; // この回に送った分だけ受信トレイに出す
  const sent = [];
  let lastError = null;
  items.forEach(function (c) {
    try {
      MailApp.sendEmail(contactMail_(c));
      sent.push(c.id);
    } catch (e) {
      lastError = e; // 送れなかった分は次の回にもう一度
    }
  });
  if (sent.length) {
    rpc_('gas_contacts_mark_notified', { p_ids: sent });
    showSentInInbox_(since);
  }
  if (lastError) throw lastError;
}

/**
 * 送ったアカウント（かけるさん）の受信トレイにも出す。
 * support@ はグループ経由で本人にも配信されるが、Gmail は自分が送ったメールと同じものとしてまとめるため
 * 「送信済み」にしか入らない。送信済みのスレッドを受信トレイに移して未読にする。
 */
function showSentInInbox_(since) {
  try {
    Utilities.sleep(5000); // 送信済みが検索に出るまで少し待つ
    const threads = GmailApp.search('in:sent -in:inbox to:' + NOTIFY.SUPPORT_TO + ' subject:"【スタンプラリー】お問い合わせ" after:' + since, 0, 50);
    if (!threads.length) return;
    GmailApp.moveThreadsToInbox(threads);
    GmailApp.markThreadsUnread(threads);
  } catch (e) {
    Logger.log('受信トレイへの移動に失敗: ' + e); // 通知自体は送れているので止めない
  }
}

function contactMail_(c) {
  const cat = NOTIFY.CATEGORY[c.category] || c.category;
  const when = Utilities.formatDate(new Date(c.created_at), 'Asia/Tokyo', 'yyyy/MM/dd HH:mm');
  const name = c.name || '（名前なし）';
  const firstLine = String(c.body).split('\n')[0].slice(0, 30);
  const body = [
    'サウナスタンプラリーのアプリから、お問い合わせが届きました。',
    'このメールに「返信」すると、お問い合わせした方（' + c.email + '）に届きます。',
    '',
    '種類：' + cat,
    'お名前：' + name,
    'メール：' + c.email,
    '受付：' + when + '（No.' + c.id + '）',
    '',
    '―― 内容 ――',
    c.body,
    '――――――',
    '',
    '対応の状況とメモは設定ページの「お問い合わせ」タブで管理できます：',
    NOTIFY.ADMIN_URL,
    '（ユーザーID：' + (c.user_id || 'なし') + '）',
  ].join('\n');
  return {
    to: NOTIFY.SUPPORT_TO,
    replyTo: c.email,
    name: NOTIFY.SENDER_NAME,
    subject: '【スタンプラリー】お問い合わせ（' + cat + '）' + name + '：' + firstLine,
    body: body,
  };
}
