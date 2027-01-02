// Supabase（プロジェクト sauna-rally・東京）。publishable key はブラウザに置いてよい公開用の鍵（RLSで守る）
window.SAUNA_RALLY_CONFIG = {
  supabaseUrl: "https://honchcusqpeeqljikcxd.supabase.co",
  supabaseAnonKey: "sb_publishable_WHuUGdA9HxnnV81VARxkeQ_lXBESJUH",
  lineProvider: "custom:line",
  // Googleログインの公式ボタン用（Supabaseの Google プロバイダーと同じクライアントID。公開してよい値）
  googleClientId: "822955085917-84r1s0nv1hmn32037o1vrg4ejb6qhr6q.apps.googleusercontent.com",
  // 施設ごとのスタンプカードを出す施設のID（例："f004"）。施設の許可をもらったものだけ入れる
  facilityCards: ["f001"],   // f001＝JIKON SAUNA TOKYO（2027-01-02 Kakeru）
};
