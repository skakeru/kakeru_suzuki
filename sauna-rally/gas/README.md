# Apps Script「スタンプラリー メール通知」

5分ごとに Supabase の RPC から未通知の分を取り、メールを送る。このフォルダは公開サイト（rally.hidane.ne.jp）にはコピーしない（deploy-sauna-rally.yml で除外）。

- `Code.gs`：共通の `rpc_(name, params)`、5分トリガーの `main()`、新着お問い合わせ → support@hidane.ne.jp（返信先＝問い合わせた人）
- `winners.gs`：当選通知（別PR）

## 設置（1回だけ）
1. Supabase で `supabase/migrations/2026-12-20-gas-notify.sql` を実行する（トークンもその中で作られる）。値は `select value from private.app_secrets where key = 'gas_token';` で出してコピーする。
2. かけるさんのアカウントで Apps Script を新規作成（名前「スタンプラリー メール通知」）、`Code.gs` を貼る。
3. スクリプトプロパティに `SUPABASE_URL`・`SUPABASE_KEY`（公開キー）・`GAS_TOKEN` を入れる。
4. `setup` を実行して権限を許可する（5分トリガーができる）。
5. アプリのマイページからテストのお問い合わせを送り、5分以内に support@ に届くかを見る。

送信はかけるさんの Gmail から（1日の上限は Workspace で1,500通）。失敗したときは Apps Script の失敗通知メールがかけるさんに届き、送れなかった分は次の回に再送される。
