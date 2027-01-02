// ステージング（https://rally.hidane.ne.jp/staging/）用の設定。公開の作業（deploy-sauna-rally.yml）が staging/config.js に置き換える。
// 本番と同じ Supabase プロジェクトの staging スキーマを使う（supabase/staging/build.sql）。スタンプ・応募・設定は本番と混ざらない
(() => {
  // 本番と同じドメインなので、端末に残す記録の名前を分ける（ログイン・スタンプ・表示設定が本番と混ざらないように）
  const P = "stg:", proto = Storage.prototype, { getItem, setItem, removeItem } = proto;
  proto.getItem = function (k) { return getItem.call(this, P + k); };
  proto.setItem = function (k, v) { return setItem.call(this, P + k, v); };
  proto.removeItem = function (k) { return removeItem.call(this, P + k); };

  // 合言葉：リンクの ?v=… で受け取って端末に残し、URLからは消す。合っていないとサーバーがキャンペーンを返さない
  const KEY = "view-code", u = new URL(location.href);
  if (u.searchParams.has("v")) {
    try { localStorage.setItem(KEY, u.searchParams.get("v").trim()); } catch (e) {}
    u.searchParams.delete("v"); history.replaceState(null, "", u.pathname + u.search + u.hash);
  }
  let code = ""; try { code = localStorage.getItem(KEY) || ""; } catch (e) {}
  code = /^[A-Za-z0-9-]{1,64}$/.test(code) ? code : "";

  const url = "https://honchcusqpeeqljikcxd.supabase.co", key = "sb_publishable_WHuUGdA9HxnnV81VARxkeQ_lXBESJUH";
  const view = code ? { "x-view-code": code } : {};
  window.SAUNA_RALLY_CONFIG = {
    env: "staging", supabaseUrl: url, supabaseAnonKey: key, lineProvider: "custom:line",
    googleClientId: "822955085917-84r1s0nv1hmn32037o1vrg4ejb6qhr6q.apps.googleusercontent.com",
    clientOptions: { db: { schema: "staging" }, global: { headers: view } },
    restHeaders: { "content-profile": "staging", ...view },
    facilityCards: ["f001"],   // f001＝JIKON SAUNA TOKYO（2027-01-02 Kakeru）   // 施設ごとのスタンプカードを出す施設のID（config.js と同じ。施設の許可をもらったものだけ）
  };

  document.addEventListener("DOMContentLoaded", async () => {
    const st = document.createElement("style");
    st.textContent = `#stgBar{position:fixed;left:8px;bottom:calc(72px + env(safe-area-inset-bottom));z-index:9999;background:#B3261E;color:#fff;font:700 11px/1 sans-serif;padding:6px 9px;border-radius:999px;pointer-events:none;opacity:.92}
      #stgGate{position:fixed;inset:0;z-index:9998;background:#fff;display:grid;place-items:center;padding:24px;font-family:"Noto Sans JP",sans-serif;color:#0B1E4F}
      #stgGate form{max-width:340px;width:100%}#stgGate h1{font-size:18px;margin:0 0 8px}#stgGate p{font-size:14px;line-height:1.7;margin:0 0 14px}
      #stgGate input,#stgGate button{width:100%;box-sizing:border-box;font:inherit;font-size:16px;padding:12px;border-radius:10px;border:1px solid #9aa6c0}#stgGate button{margin-top:10px;background:#0B1E4F;color:#fff;border:0;font-weight:700}`;
    const bar = document.createElement("div"); bar.id = "stgBar"; bar.textContent = "確認用（ステージング）";
    document.head.append(st); document.body.append(bar);
    const base = document.getElementById("base");   // qr.html：確認用のQRは確認用のページを開く
    if (base) base.value = location.origin + location.pathname.replace(/qr\.html$/, "");
    if (/\/(admin|qr)\.html$/.test(location.pathname)) return;   // 運営のログインで守られている

    let ok = false;
    try {
      const r = await fetch(url + "/rest/v1/rpc/view_check", { method: "POST", headers: { apikey: key, "content-type": "application/json", "content-profile": "staging", ...view }, body: "{}" });
      if (!r.ok) return;   // 通信の不調では閉じ込めない（中身はサーバーが守っている）
      ok = await r.json();
    } catch (e) { return; }
    if (ok) return;
    const g = document.createElement("div"); g.id = "stgGate";
    g.innerHTML = `<form><h1>確認用のページです</h1><p>公開前の内容を確認するためのページです。受け取った合言葉を入力するか、合言葉付きのリンクから開いてください。</p>
      <input name="v" aria-label="合言葉" autocomplete="off" autocapitalize="off" required placeholder="合言葉"><button>開く</button></form>`;
    if (code) { const p = document.createElement("p"); p.style.color = "#B3261E"; p.textContent = "合言葉が違います。"; g.querySelector("form").append(p); }
    g.querySelector("form").onsubmit = e => { e.preventDefault(); localStorage.setItem(KEY, e.target.v.value.trim()); location.reload(); };
    document.body.append(g);
  });
})();
