/**
 * 当選・発送のお知らせメール（Code.gs の main() から5分ごとに呼ばれる）
 *
 * 設定ページで運営が「当選メールを送る」「発送メールを送る」を押した分だけ送る（抽選しただけでは送らない。2026-12-20 Kakeru指示）。
 * - 当選メールを送るを押した当選 → 「当選のお知らせ」
 * - 発送メールを送るを押した発送済み → 「発送のお知らせ」
 * 取り出した時点で Supabase 側は「送った」になる。送れなかった分は gas_notice_failed で戻し、次の回にもう一度送る。
 *
 * 送信元：support@hidane.ne.jp。
 *   このスクリプトを動かすGoogleアカウントの Gmail に、support@ を「他のメールアドレスを追加（別のアドレスから送信）」で
 *   登録しておくと、差出人が support@ になる。登録していないときは、そのアカウントの差出人で送り、返信先を support@ にする。
 * 役割（2026-12-20 Kakeru決定）：当選の連絡は HIDANE（このメール）、景品の発送は株式会社ブレインスリープ。
 */

const WIN = {
  FROM: 'support@hidane.ne.jp',
  SENDER_NAME: 'サウナコレクション スタンプラリー事務局',
  APP_URL: 'https://rally.hidane.ne.jp/',
  CONTACT_URL: 'https://rally.hidane.ne.jp/#my/contact',
};

function notifyWinners_() {
  const items = rpc_('gas_win_notices', {}).items || [];
  if (!items.length) return;
  const aliases = GmailApp.getAliases();
  const useFrom = aliases.indexOf(WIN.FROM) >= 0;
  const failed = { win: [], ship: [] };
  let lastError = null;
  items.forEach(function (it) {
    const m = winMail_(it);
    try {
      const opt = { name: WIN.SENDER_NAME, replyTo: WIN.FROM };
      if (useFrom) opt.from = WIN.FROM;
      GmailApp.sendEmail(it.email, m.subject, m.body, opt);
    } catch (e) {
      failed[it.kind].push(it.id);
      lastError = e;
    }
  });
  if (failed.win.length) rpc_('gas_notice_failed', { p_ids: failed.win, p_kind: 'win' });
  if (failed.ship.length) rpc_('gas_notice_failed', { p_ids: failed.ship, p_kind: 'ship' });
  if (lastError) throw lastError; // トリガーの失敗通知メールで気づける
}

/** メールの件名と本文（テストは testWinMail() で） */
function winMail_(it) {
  const prize = 'スタンプ' + it.tier_n + '個「' + it.tier + '」';
  const addr = '〒' + (it.postal_code || '') + ' ' + (it.prefecture || '') + (it.address || '') + (it.building ? ' ' + it.building : '');
  const from = it.share_to ? it.share_to + 'から' : '';
  const head = [it.full_name + ' 様', '', '「' + it.campaign + '」にご参加いただき、ありがとうございます。'];
  const foot = [
    '',
    '―― お届け先（応募のときに入力いただいた内容） ――',
    it.full_name + ' 様',
    addr,
    '――――――',
    '',
    'お届け先を変えたいとき、お届けについてのお問い合わせは、アプリのマイページ「お問い合わせ」から、またはこのメールへの返信でご連絡ください。',
    WIN.CONTACT_URL,
    '',
    '※ このメールはアプリから自動でお送りしています。返信は事務局（' + WIN.FROM + '）に届きます。',
    '※ お心当たりのない方は、お手数ですがこのメールを破棄してください。',
    '',
    'サウナコレクション スタンプラリー事務局（株式会社HIDANE）',
    WIN.APP_URL,
  ];
  if (it.kind === 'ship') {
    return {
      subject: '【' + it.campaign + '】景品を発送しました',
      body: head.concat([
        '',
        prize + 'を、' + from + '発送しました。',
        '届くまで、もう少しお待ちください。',
      ], foot).join('\n'),
    };
  }
  const lines = it.lottery
    ? ['', '厳正な抽選の結果、' + prize + 'に当選されました。おめでとうございます！']
    : ['', prize + 'をお届けします。'];
  lines.push('応募のときに入力いただいたお届け先に、' + from + (it.shipped ? '発送しました。' : '発送します。'));
  if (it.ship_note && !it.shipped) lines.push(it.ship_note);
  if (it.reply_ask && !it.shipped) lines.push('', '【お願い】' + it.reply_ask);
  lines.push(it.reply_ask && !it.shipped ? '当選の権利の譲渡・換金、景品の交換はできません。' : 'お手続きは不要です。当選の権利の譲渡・換金、景品の交換はできません。');
  return {
    subject: '【' + it.campaign + '】' + (it.lottery ? '当選のお知らせ' : '景品のお届けについて'),
    body: head.concat(lines, foot).join('\n'),
  };
}

/** 文面の確認用：自分宛てに見本を1通送る（Supabase は触らない） */
function testWinMail() {
  const me = Session.getActiveUser().getEmail();
  const sample = {
    kind: 'win', lottery: true, shipped: false, campaign: 'ブレインスリープ 雲上整眠 スタンプラリー', tier_n: 5, tier: 'TOTONOW×雲上整眠 コラボTシャツ（Lサイズ）',
    full_name: '見本 太郎', email: me, postal_code: '100-0001', prefecture: '東京都', address: '千代田区千代田1-1', building: '',
    share_to: '株式会社ブレインスリープ', reply_ask: '', ship_note: '2027年4月下旬ごろの発送を予定しています。',
  };
  [sample, Object.assign({}, sample, { kind: 'ship' })].forEach(function (it) {
    const m = winMail_(it);
    GmailApp.sendEmail(me, '（見本）' + m.subject, m.body, { name: WIN.SENDER_NAME, replyTo: WIN.FROM });
  });
}
