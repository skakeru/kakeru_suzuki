// Supabase（プロジェクト sauna-rally・東京）。publishable key はブラウザに置いてよい公開用の鍵（RLSで守る）
window.SAUNA_RALLY_CONFIG = {
  supabaseUrl: "https://honchcusqpeeqljikcxd.supabase.co",
  supabaseAnonKey: "sb_publishable_WHuUGdA9HxnnV81VARxkeQ_lXBESJUH",
  lineProvider: "custom:line",
  // Googleログインの公式ボタン用（Supabaseの Google プロバイダーと同じクライアントID。公開してよい値）
  // 一時停止中（Googleの設定反映待ち）: googleClientId: "822955085917-84r1s0nv1hmn32037o1vrg4ejb6qhr6q.apps.googleusercontent.com",
};
