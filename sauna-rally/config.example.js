// Supabase でサーバー判定とログインを使うときは、このファイルを config.js にコピーして値を入れる。
// config.js が無いときは、ブラウザ内だけで動くプロトタイプとして動く（ログインは使えない）。
window.SAUNA_RALLY_CONFIG = {
  supabaseUrl: "https://xxxx.supabase.co",
  supabaseAnonKey: "公開用の anon key（publishable key）",
  lineProvider: "custom:line",   // Supabase の Custom OAuth/OIDC Providers に登録した LINE の識別子
};
