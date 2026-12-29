/* スタンプラリー設定ページ（admin.html）の「お問い合わせ」タブ
   アプリのマイページのフォームから届いたもの（RPC admin_list_contacts / admin_update_contact、管理者だけ）。
   A・$・esc・alertBox は admin.html のもの。 */
const CONTACTS = (() => {
  const CAT = { stamp: "スタンプ・記録", prize: "景品・応募", account: "ログイン・アカウント・削除", facility: "施設の情報", other: "その他" };
  const ST = { new: "未対応", doing: "対応中", done: "対応済み" };
  const C = { rows: null, filter: "open" };
  const fmt = t => t ? new Date(Date.parse(t) + 9 * 3600e3).toISOString().slice(0, 16).replace("T", " ") : "";
  async function load() {
    const { data, error } = await A.client.rpc("admin_list_contacts");
    if (error) { C.rows = []; C.err = error.message; return; }
    C.rows = data || []; C.err = "";
    const q = await A.client.rpc("admin_facility_requests"); C.reqs = q.error ? [] : (q.data || []); C.reqErr = q.error ? q.error.message : "";
  }
  /* 施設の追加リクエスト：同じ名前をまとめて、多い順 */
  function reqHTML() {
    const rs = C.reqs || [];
    return `<div class="card"><h2 style="margin:0 0 4px">施設の追加リクエスト（${rs.length}施設）</h2>
      <p class="small muted">アプリの「追加をリクエスト」から届いたサウナです。同じ名前はまとめて、多い順に並べています。</p>
      ${C.reqErr ? `<p class="small" style="color:#B3261E">読み込めませんでした：${esc(C.reqErr)}</p>` : ""}
      ${rs.length ? rs.map(r => `<div class="row" style="border-top:1px solid #E3E8F0;padding:10px 0;justify-content:space-between;gap:8px"><span><b>${esc(r.name)}</b>${r.areas ? `<span class="small muted">　${esc(r.areas)}</span>` : ""}<br><span class="small muted">${r.n}人・最新 ${fmt(r.last_at)}</span></span>
        <button class="btn line" data-reqdone="${esc(r.key)}">対応済みにする</button></div>`).join("") : C.reqErr ? "" : `<p class="small muted">未対応のリクエストはありません。</p>`}</div>`;
  }
  function count() { return (C.rows || []).filter(r => r.status === "new").length; }
  function draw() {
    const rs = (C.rows || []).filter(r => C.filter === "all" || (C.filter === "open" ? r.status !== "done" : r.status === "done"));
    $("#main").innerHTML = `<div class="card"><div class="row" style="justify-content:space-between"><h2 style="margin:0">お問い合わせ（未対応 ${count()}件）</h2>
      <div class="row"><select id="ctFilter"><option value="open" ${C.filter === "open" ? "selected" : ""}>未対応・対応中</option><option value="done" ${C.filter === "done" ? "selected" : ""}>対応済み</option><option value="all" ${C.filter === "all" ? "selected" : ""}>すべて</option></select>
      <button class="btn line" id="ctReload">読み込み直す</button></div></div>
      <p class="small muted">アプリのマイページ「お問い合わせ」から届いた内容です。返信はメールで行い、終わったら「対応済み」にしてください。</p>
      ${C.err ? `<p class="small" style="color:#B3261E">読み込めませんでした：${esc(C.err)}（本番SQL 2026-12-20-contacts.sql が入っているか確認）</p>` : ""}
      ${rs.length ? rs.map(r => `<div class="ct" style="border-top:1px solid #E3E8F0;padding:12px 0">
        <div class="row" style="justify-content:space-between;gap:8px"><b>${esc(CAT[r.category] || r.category)}</b><span class="small muted">No.${r.id}・${fmt(r.created_at)}</span></div>
        <div class="small" style="margin:4px 0">${esc(r.name || "（お名前なし）")}・<a href="mailto:${esc(encodeURIComponent(r.email))}?subject=${encodeURIComponent("Re: サウナコレクションスタンプラリーへのお問い合わせ（No." + r.id + "）")}">${esc(r.email)}</a>${r.user_id ? `・<span class="muted">ID ${esc(r.user_id.slice(0, 8))}</span>` : ""}</div>
        <div style="white-space:pre-wrap;background:#F5F7FA;border-radius:8px;padding:8px 10px;font-size:14px">${esc(r.body)}</div>
        <div class="row" style="margin-top:6px;gap:6px"><select data-ctst="${r.id}">${Object.entries(ST).map(([k, l]) => `<option value="${k}" ${r.status === k ? "selected" : ""}>${l}</option>`).join("")}</select>
          <input data-ctnote="${r.id}" value="${esc(r.note || "")}" placeholder="メモ（運営だけ）" style="flex:1;min-width:160px"><button class="btn line" data-ctsave="${r.id}">保存</button></div></div>`).join("")
        : `<p class="small muted">該当するお問い合わせはありません。</p>`}</div>${reqHTML()}`;
  }
  async function route() { if (!C.rows) { $("#main").innerHTML = `<div class="card">読み込んでいます…</div>`; await load(); } draw(); }
  document.addEventListener("change", e => { if (e.target.id === "ctFilter") { C.filter = e.target.value; draw(); } });
  document.addEventListener("click", async e => {
    const t = e.target;
    if (t.id === "ctReload") { await load(); return draw(); }
    if (t.dataset && t.dataset.reqdone !== undefined) {
      t.disabled = true;
      const { data, error } = await A.client.rpc("admin_facility_request_done", { p_key: t.dataset.reqdone });
      if (error || !data || !data.ok) { alertBox("保存できませんでした" + (error ? "：" + error.message : "")); t.disabled = false; return; }
      C.reqs = C.reqs.filter(r => r.key !== t.dataset.reqdone); return draw();
    }
    if (t.dataset && t.dataset.ctsave) {
      const id = +t.dataset.ctsave, st = document.querySelector(`[data-ctst="${id}"]`).value, note = document.querySelector(`[data-ctnote="${id}"]`).value;
      t.disabled = true;
      const { data, error } = await A.client.rpc("admin_update_contact", { p_id: id, p_status: st, p_note: note });
      if (error || !data || !data.ok) { alertBox("保存できませんでした" + (error ? "：" + error.message : "")); t.disabled = false; return; }
      const r = C.rows.find(x => x.id === id); if (r) { r.status = st; r.note = note; }
      draw();
    }
  });
  return { route, load };
})();
