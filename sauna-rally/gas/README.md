# Apps Script「スタンプラリー メール通知」

5分ごとに Supabase の RPC から未通知の分を取り、メールを送る。このフォルダは公開サイト（rally.hidane.ne.jp）にはコピーしない（deploy-sauna-rally.yml で除外）。

- `Code.gs`：共通の `rpc_(name, params)`、5分トリガーの `main()`、新着お問い合わせ → support@hidane.ne.jp（返信先＝問い合わせた人）
- `winners.gs`：当選・発送のお知らせ → 当選者本人（差出人 support@。RPC `gas_win_notices`・`gas_notice_failed`）

## 設置（1回だけ）
1. Supabase で `supabase/migrations/2026-12-20-gas-notify.sql` を実行する（トークンもその中で作られる）。値は `select value from private.app_secrets where key = 'gas_token';` で出してコピーする。
2. かけるさんのアカウントで Apps Script を新規作成（名前「スタンプラリー メール通知」）、`Code.gs` を貼る。
3. スクリプトプロパティに `GAS_TOKEN` を入れる（Supabase の URL と公開キーはコードに直接書いてある）。
4. `setup` を実行して権限を許可する（5分トリガーができる）。
5. アプリのマイページからテストのお問い合わせを送り、5分以内に support@ に届くかを見る。

送信はかけるさんの Gmail から（1日の上限は Workspace で1,500通）。失敗したときは Apps Script の失敗通知メールがかけるさんに届き、送れなかった分は次の回に再送される。

## 当選・発送のお知らせ（winners.gs）を足す
1. Supabase で `supabase/migrations/2026-12-20-win-notices.sql` を実行（`2026-12-20-gas-notify.sql` のあと）。
2. 同じ Apps Script に「スクリプト」を足して名前を `winners`、`winners.gs` を貼る。`main()` は変えなくてよい。
3. 差出人を support@ にするには、スクリプトを動かすアカウントの Gmail → 設定 → アカウント →「他のメールアドレスを追加」で support@hidane.ne.jp を登録（確認メールは support@ のグループに届く）。登録しないと、かけるさんのアドレスから送り、返信先が support@ になる。
4. `testWinMail` を実行すると、自分宛てに当選・発送の見本が1通ずつ届く（Supabase は触らない）。

流れ：設定ページで抽選（メールは送らない）→ 結果を確かめて「当選メールを送る」→ 5分以内に当選メール →「発送用CSV」を発送担当（BS）へ → 発送が終わったら「まとめて発送済みにする」→「発送メールを送る」→ 5分以内に発送メール。メールは必ずボタンを押したときだけ送る（2026-12-20 Kakeru指示、migrations/2026-12-20-win-mail-manual.sql）。送った日時は設定ページの応募一覧「連絡」列とCSVに出る。当選メールの「送る」を押したあとは抽選をやり直せない。
