/* スタンプラリー設定ページ（admin.html）の「施設」タブ：施設の追加・編集
   施設の正本は Supabase の facilities（RPC facility_list / admin_save_facility / admin_delete_facility）。
   facilities.json はサーバーにつながらないときの予備で、ここでの変更は入らない。
   A・$・esc・alertBox は admin.html のもの。 */
const FAC = (() => {
  const PREFS = "北海道 青森県 岩手県 宮城県 秋田県 山形県 福島県 茨城県 栃木県 群馬県 埼玉県 千葉県 東京都 神奈川県 新潟県 富山県 石川県 福井県 山梨県 長野県 岐阜県 静岡県 愛知県 三重県 滋賀県 京都府 大阪府 兵庫県 奈良県 和歌山県 鳥取県 島根県 岡山県 広島県 山口県 徳島県 香川県 愛媛県 高知県 福岡県 佐賀県 長崎県 熊本県 大分県 宮崎県 鹿児島県 沖縄県".split(" ");
  const SEIREI = "札幌 仙台 さいたま 千葉 横浜 川崎 相模原 新潟 静岡 浜松 名古屋 京都 大阪 堺 神戸 岡山 広島 北九州 福岡 熊本".split(" ");
  const GEO = { bs: "BS公式マップ", addr: "住所（番地まで）", area: "住所（町・字まで）", checked: "Googleマップで確認済み", admin: "設定ページで指定" };
  const ERR = { need_name: "施設名を入れてください", bad_pref: "都道府県を選んでください", bad_latlng: "位置（緯度・経度）を決めてください。住所から出すか、地図をクリックしてください", bad_ig: "紹介投稿のURLは https://www.instagram.com/… の形で入れてください", bad_stamp: "スタンプ画像をアップロードし直してください", in_use: "スタンプやキャンペーンで使われている施設は消せません。「アプリに公開する」を外して非公開にしてください", not_found: "施設が見つかりません", not_admin: "運営メンバーではありません" };
  const F = { q: "", pref: "", filter: "all", edit: null, map: null, marker: null };
  const v = x => esc(x ?? "");

  async function load() {
    const { data, error } = await A.client.rpc("facility_list", { p_all: true });
    if (!error && Array.isArray(data) && data.length) { A.facilities = data; return; }
    if (error) console.warn("facility_list", error);
    A.facilities = await (await fetch("facilities.json")).json();   // まだDB側の準備（SQL）が無いとき
    A.facilitiesFromJson = true;
  }
  const isAdded = f => f.geo === "admin" || +f.id.slice(1) > 435;   // 設定ページで足した施設（f436〜）
  function list() {
    const q = F.q.trim().toLowerCase();
    return A.facilities.filter(f =>
      (!q || (f.name + (f.short || "") + (f.pref || "") + (f.city || "") + (f.addr || "") + f.id).toLowerCase().includes(q)) &&
      (!F.pref || f.pref === F.pref) &&
      (F.filter === "all" || (F.filter === "added" && isAdded(f)) || (F.filter === "hidden" && f.hidden) ||
       (F.filter === "pending" && f.pending) || (F.filter === "nostamp" && !f.stamp)));
  }
  function stampHTML(f, w = 96) {
    return f.stamp ? `<img src="${v(f.stamp)}" alt="" style="width:${w}px;height:${Math.round(w * 182 / 320)}px;object-fit:contain;display:block">`
      : `<span class="muted small" style="display:inline-block;width:${w}px">文字スタンプ</span>`;
  }
  function rows() {
    const fs = list();
    return fs.slice(0, 300).map(f => `<tr><td>${stampHTML(f, 72)}</td><td>${v(f.id)}</td>
      <td style="white-space:normal;min-width:180px"><b>${v(f.name)}</b>${f.short && f.short !== f.name ? `<br><span class="small muted">表示名：${v(f.short)}</span>` : ""}</td>
      <td>${v(f.pref)}${v(f.city)}</td>
      <td>${(f.source || []).includes("bs") ? `<span class="pill">BS設置</span> ` : ""}${(f.source || []).includes("saucolle") || f.ig ? `<span class="pill">サウコレ紹介</span> ` : ""}${isAdded(f) ? `<span class="pill">追加</span>` : ""}</td>
      <td>${f.hidden ? `<span class="pill draft">非公開</span>` : f.pending ? `<span class="pill draft">位置確認中</span>` : `<span class="pill pub">公開中</span>`}</td>
      <td><a class="btn line" href="#fac/${v(f.id)}" style="text-decoration:none">編集</a></td></tr>`).join("")
      + (fs.length > 300 ? `<tr><td colspan="7" class="muted small">ほか ${fs.length - 300} 件（検索で絞り込んでください）</td></tr>` : "")
      || `<tr><td colspan="7" class="muted">見つかりません</td></tr>`;
  }
  function drawList() {
    const n = A.facilities.length, pub = A.facilities.filter(f => !f.hidden && !f.pending).length, added = A.facilities.filter(isAdded).length;
    $("#main").innerHTML = `<div class="card"><div class="row" style="justify-content:space-between"><h2 style="margin:0">施設（${n}件）</h2><a class="btn" href="#fac/new" style="text-decoration:none">＋ 新しい施設を追加</a></div>
      <p class="small muted" style="margin:6px 0 10px">ここで保存した施設は、そのままアプリの地図・スタンプ帳に出ます（非公開・位置確認中の施設は押せません）。公開中 ${pub} 件・設定ページで追加 ${added} 件。</p>
      ${A.facilitiesFromJson ? `<div class="msg small" style="margin-bottom:10px">サーバー側の準備（SQL：migrations/2026-12-05-facility-settings.sql）がまだなので、表示だけです。保存はできません。</div>` : ""}
      <div class="row" style="margin-bottom:10px"><input id="fxQ" placeholder="施設名・住所・IDで探す" value="${v(F.q)}" style="width:260px">
        <select id="fxPref"><option value="">都道府県：すべて</option>${PREFS.map(p => `<option ${p === F.pref ? "selected" : ""}>${p}</option>`).join("")}</select>
        <select id="fxFilter">${[["all", "すべて"], ["added", "設定ページで追加"], ["hidden", "非公開"], ["pending", "位置確認中"], ["nostamp", "スタンプ画像なし"]].map(([k, l]) => `<option value="${k}" ${k === F.filter ? "selected" : ""}>${l}</option>`).join("")}</select></div>
      <div class="tbl"><table><thead><tr><th>スタンプ</th><th>ID</th><th>施設名</th><th>所在地</th><th>種類</th><th>状態</th><th></th></tr></thead><tbody id="fxRows">${rows()}</tbody></table></div></div>`;
  }

  /* ---- 編集 ---- */
  function newFac() { return { id: "", name: "", short: "", pref: "", city: "", addr: "", lat: null, lng: null, radius: 300, ig: "", source: [], stamp: "", hidden: false, pending: false, _new: true }; }
  function near(f) {   // 同じ施設を二重に登録しないための目安：300m以内か、名前が同じ
    if (f.lat == null) return [];
    const d = (a, b) => { const R = 6371e3, r = x => x * Math.PI / 180, dl = r(b.lat - a.lat), dn = r(b.lng - a.lng); const h = Math.sin(dl / 2) ** 2 + Math.cos(r(a.lat)) * Math.cos(r(b.lat)) * Math.sin(dn / 2) ** 2; return 2 * R * Math.asin(Math.sqrt(h)); };
    const nm = s => String(s || "").replace(/\s/g, "").toLowerCase();
    return A.facilities.filter(x => x.id !== f.id).map(x => ({ x, m: d(f, x) })).filter(({ x, m }) => m < 300 || (f.name && nm(x.name) === nm(f.name))).sort((a, b) => a.m - b.m).slice(0, 5);
  }
  function nearHTML(f) {
    const ns = near(f); if (!ns.length) return "";
    return `<div class="msg small" style="background:#FFF3DC">近くに登録済みの施設があります。同じ施設ではないか確かめてください：${ns.map(({ x, m }) => `<a href="#fac/${v(x.id)}">${v(x.name)}</a>（${Math.round(m)}m）`).join("、")}</div>`;
  }
  function drawEditor() {
    if (F.map) { F.map.remove(); F.map = null; F.circle = null; F.marker = null; }
    const f = F.edit;
    $("#main").innerHTML = `<div class="card"><div class="row" style="justify-content:space-between"><h2 style="margin:0">${f._new ? "新しい施設を追加" : `施設を編集（${v(f.id)}）`}</h2><a href="#fac" class="small">← 一覧に戻る</a></div>
    <div class="form" style="margin-top:12px" id="fform">
      <div class="sec">基本</div>
      <div><label>施設名</label><input data-f="name" value="${v(f.name)}" placeholder="例：サウナ〇〇"></div>
      <div><label>アプリでの表示名（空欄なら施設名）</label><input data-f="short" value="${v(f.short === f.name ? "" : f.short)}"></div>
      <div><label>都道府県</label><select data-f="pref"><option value="">選んでください</option>${PREFS.map(p => `<option ${p === f.pref ? "selected" : ""}>${p}</option>`).join("")}</select></div>
      <div><label>市区町村（地図のふきだしに出ます）</label><input data-f="city" value="${v(f.city)}" placeholder="例：渋谷区"></div>
      <div class="full"><label>住所</label><div class="row"><input data-f="addr" value="${v(f.addr)}" placeholder="例：東京都渋谷区道玄坂1-2-3" style="flex:1;min-width:240px"><button class="btn line" id="fxGeo">住所から位置を出す</button>
        <a class="btn line" id="fxGmap" href="https://www.google.com/maps/search/?api=1&query=${encodeURIComponent((f.name || "") + " " + (f.addr || ""))}" target="_blank" rel="noopener" style="text-decoration:none">Googleマップで見る ↗</a></div></div>

      <div class="sec">位置（スタンプを押せる場所の中心）</div>
      <div class="full"><div id="fxMap" style="height:340px;border-radius:12px;border:1px solid var(--line)"></div>
        <p class="small muted" style="margin:6px 0 0">住所から出した位置は数百m〜数kmずれることがあります。Googleマップで施設のピンを確かめ、地図のピンをドラッグするか地図をクリックして合わせてください。Googleマップのピンを右クリックして出る「35.6, 139.7」の数字を下に貼っても合わせられます。</p></div>
      <div><label>緯度, 経度（Googleマップの数字を貼れます）</label><input id="fxLL" value="${f.lat != null ? `${f.lat}, ${f.lng}` : ""}" placeholder="35.658034, 139.701636"></div>
      <div><label>押せる範囲（m）</label><input type="number" data-f="radius" min="100" step="50" value="${v(f.radius)}"></div>
      <div class="full" id="fxNear">${nearHTML(f)}</div>

      <div class="sec">サウコレ！紹介・種類</div>
      <div class="full"><label>サウコレ！の紹介投稿URL（任意。あるとアプリの施設ページにリンクが出ます）</label><input data-f="ig" value="${v(f.ig)}" placeholder="https://www.instagram.com/reel/…/"></div>
      <div><label class="chk"><input type="checkbox" id="fxBS" ${(f.source || []).includes("bs") ? "checked" : ""}> ブレインスリープ設置施設</label></div>

      <div class="sec">スタンプ画像</div>
      <div class="full row" style="align-items:flex-start;gap:20px"><div id="fxStamp" style="background:#EEF3F8;border-radius:12px;padding:12px">${stampHTML(f, 200)}</div>
        <div style="flex:1;min-width:260px">
          <label>施設のロゴを吹き出しに入れて作る（透過PNGか白背景のロゴがおすすめ）</label><input type="file" id="fxLogo" accept="image/*">
          <label style="margin-top:10px">または、できあがったスタンプ画像をそのまま使う（横320×縦182くらい）</label><input type="file" id="fxStampFile" accept="image/*">
          ${f.stamp ? `<div style="margin-top:8px"><button class="btn line" id="fxStampClear">画像を外す（文字スタンプにする）</button></div>` : ""}
          <p class="small muted" style="margin:6px 0 0">画像がないときは、施設名の文字スタンプになります。</p></div></div>

      <div class="sec">公開</div>
      <div><label class="chk"><input type="checkbox" id="fxPub" ${f.hidden ? "" : "checked"}> アプリに公開する（外すと非公開。地図にも出ません）</label></div>
      <div><label class="chk"><input type="checkbox" id="fxPending" ${f.pending ? "checked" : ""}> 位置を確認中にする（地図に出さず、押せません）</label></div>
    </div>
    <div class="row" style="margin-top:16px;justify-content:space-between"><div class="row"><button class="btn" id="fxSave" ${A.facilitiesFromJson ? "disabled" : ""}>保存する</button><a href="#fac" class="btn line" style="text-decoration:none">やめる</a></div>
      ${f._new ? "" : `<button class="btn ng" id="fxDel">この施設を消す</button>`}</div></div>`;
    drawMap();
  }
  function readForm() {
    const f = F.edit;
    document.querySelectorAll("#fform [data-f]").forEach(el => { const k = el.dataset.f; f[k] = el.type === "number" ? (el.value === "" ? null : +el.value) : el.value.trim(); });
    if (!f.short) f.short = f.name;
    const s = new Set(f.source || []); $("#fxBS").checked ? s.add("bs") : s.delete("bs"); f.source = [...s];
    f.hidden = !$("#fxPub").checked; f.pending = $("#fxPending").checked;
  }

  /* ---- 地図（Leaflet。アプリと同じOpenStreetMap） ---- */
  async function leaflet() {
    if (window.L) return;
    const css = document.createElement("link"); css.rel = "stylesheet"; css.href = "https://cdn.jsdelivr.net/npm/leaflet@1.9.4/dist/leaflet.css"; document.head.appendChild(css);
    await new Promise((res, rej) => { const s = document.createElement("script"); s.src = "https://cdn.jsdelivr.net/npm/leaflet@1.9.4/dist/leaflet.js"; s.onload = res; s.onerror = rej; document.head.appendChild(s); });
  }
  async function drawMap() {
    try { await leaflet(); } catch (e) { $("#fxMap").innerHTML = `<p class="muted small" style="padding:12px">地図を読み込めませんでした。緯度・経度を直接入れてください。</p>`; return; }
    const f = F.edit, el = $("#fxMap"); if (!el) return;
    const m = F.map = L.map(el).setView(f.lat != null ? [f.lat, f.lng] : [36.2, 138.2], f.lat != null ? 17 : 5);
    L.tileLayer("https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png", { maxZoom: 19, attribution: '&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a>' }).addTo(m);
    // ほかの施設（重複の確認用）
    A.facilities.filter(x => x.id !== f.id).forEach(x => L.circleMarker([x.lat, x.lng], { radius: 5, color: "#66748C", weight: 1, fillOpacity: .6 }).bindTooltip(x.name).addTo(m));
    F.marker = null; if (f.lat != null) place(f.lat, f.lng, false);
    m.on("click", e => place(e.latlng.lat, e.latlng.lng, false));
  }
  function place(lat, lng, fly = true) {
    const f = F.edit; f.lat = +(+lat).toFixed(6); f.lng = +(+lng).toFixed(6);
    if (F.map) {
      if (!F.marker) { F.marker = L.marker([f.lat, f.lng], { draggable: true }).addTo(F.map); F.marker.on("dragend", () => { const p = F.marker.getLatLng(); place(p.lat, p.lng, false); }); }
      else F.marker.setLatLng([f.lat, f.lng]);
      if (F.circle) F.circle.remove(); F.circle = L.circle([f.lat, f.lng], { radius: f.radius || 300, color: "#0D2B6B", weight: 1, fillOpacity: .08 }).addTo(F.map);
      if (fly) F.map.setView([f.lat, f.lng], 17);
    }
    const ll = $("#fxLL"); if (ll && document.activeElement !== ll) ll.value = `${f.lat}, ${f.lng}`;
    const nb = $("#fxNear"); if (nb) nb.innerHTML = nearHTML(f);
  }
  function cityOf(pref, addr) {   // 住所から市区町村を取り出す（目安。違っていたら手で直す）
    let r = String(addr || "").replace(/^\s*〒?\d{3}-?\d{4}\s*/, ""); if (pref && r.startsWith(pref)) r = r.slice(pref.length);
    const sr = SEIREI.find(s => r.startsWith(s + "市")); if (sr) { const m = r.match(new RegExp("^" + sr + "市(.+?区)")); return sr + "市" + (m ? m[1] : ""); }
    if (pref === "東京都") { const m = r.match(/^(.+?区)/); if (m && !/[市町村郡]/.test(m[1])) return m[1]; }
    const m = r.match(/^([^郡]+?郡)?([^郡]+?[市町村])/); if (!m) return "";
    return m[1] && m[2].startsWith("市") ? m[1] + "市" : m[2];
  }
  async function geocode() {
    readForm(); const f = F.edit; let q = f.addr;
    if (!q) { alertBox("住所を入れてください"); return; }
    try {
      const r = await (await fetch("https://msearch.gsi.go.jp/address-search/AddressSearch?q=" + encodeURIComponent(q))).json();
      if (!r || !r.length) { alertBox("住所から位置を出せませんでした。地図をクリックして決めてください"); return; }
      const [lng, lat] = r[0].geometry.coordinates, title = r[0].properties.title || "";
      if (!f.pref) { const p = PREFS.find(p => q.startsWith(p) || title.startsWith(p)); if (p) f.pref = p; }
      if (!f.city) f.city = cityOf(f.pref, q.startsWith(f.pref || "-") ? q : (f.pref || "") + q);
      f.lat = +lat.toFixed(6); f.lng = +lng.toFixed(6); drawEditor();
      alertBox(`住所から位置を出しました（${title}）。Googleマップの施設ピンと見比べて、ずれていたらピンを動かしてください`);
    } catch (e) { alertBox("国土地理院の住所検索につながりませんでした：" + (e.message || e)); }
  }

  /* ---- スタンプ画像（320×182、WebP）。ロゴは空の吹き出し（img/stamp-blank.png）の中に入れる ---- */
  const loadImg = src => new Promise((res, rej) => { const i = new Image(); i.crossOrigin = "anonymous"; i.onload = () => res(i); i.onerror = rej; i.src = src; });
  async function makeStamp(file, withBalloon) {
    const cv = document.createElement("canvas"); cv.width = 320; cv.height = 182; const g = cv.getContext("2d");
    const img = await createImageBitmap(file);
    if (withBalloon) {
      g.drawImage(await loadImg("img/stamp-blank.png"), 0, 0, 320, 182);
      // ロゴの白い余白を切り詰めてから、吹き出しの内側（200×86）に収める
      const t = document.createElement("canvas"); t.width = img.width; t.height = img.height; const tg = t.getContext("2d"); tg.drawImage(img, 0, 0);
      const d = tg.getImageData(0, 0, t.width, t.height).data; let x0 = t.width, y0 = t.height, x1 = -1, y1 = -1;
      for (let y = 0; y < t.height; y++) for (let x = 0; x < t.width; x++) { const i = (y * t.width + x) * 4; if (d[i + 3] > 20 && (d[i] < 235 || d[i + 1] < 235 || d[i + 2] < 235)) { if (x < x0) x0 = x; if (x > x1) x1 = x; if (y < y0) y0 = y; if (y > y1) y1 = y; } }
      if (x1 < 0) { x0 = 0; y0 = 0; x1 = t.width - 1; y1 = t.height - 1; }
      const w = x1 - x0 + 1, h = y1 - y0 + 1, s = Math.min(200 / w, 86 / h), dw = w * s, dh = h * s;
      g.drawImage(t, x0, y0, w, h, 160 - dw / 2, 78 - dh / 2, dw, dh);
    } else {
      const s = Math.min(320 / img.width, 182 / img.height), dw = img.width * s, dh = img.height * s;
      g.drawImage(img, (320 - dw) / 2, (182 - dh) / 2, dw, dh);
    }
    let blob = await new Promise(r => cv.toBlob(r, "image/webp", 0.9)), ext = "webp";
    if (!blob || blob.type !== "image/webp") { blob = await new Promise(r => cv.toBlob(r, "image/png")); ext = "png"; }
    const path = `stamps/${(F.edit.id || "new")}-${Date.now()}.${ext}`;
    const { error } = await A.client.storage.from("facility-stamps").upload(path, blob, { contentType: blob.type, upsert: true });
    if (error) { alertBox("画像を送れませんでした：" + error.message); return; }
    readForm(); F.edit.stamp = A.client.storage.from("facility-stamps").getPublicUrl(path).data.publicUrl;
    drawEditor();
  }

  async function save() {
    readForm(); const f = F.edit;
    const p = { ...f }; delete p._new; delete p.updated;
    if (f._new) p.id = "";
    const { data, error } = await A.client.rpc("admin_save_facility", { p });
    if (error || !data || !data.ok) { alertBox(error ? error.message : (ERR[data && data.code] || (data && data.code) || "保存できませんでした")); window.scrollTo(0, 0); return; }
    await load(); location.hash = "#fac"; setTimeout(() => alertBox(`${f.name}（${data.id}）を保存しました。アプリに反映されています`), 50);
  }
  async function del() {
    const f = F.edit; if (!confirm(`「${f.name}」を消しますか？元に戻せません。`)) return;
    const { data, error } = await A.client.rpc("admin_delete_facility", { p_id: f.id });
    if (error || !data || !data.ok) { alertBox(error ? error.message : (ERR[data && data.code] || data.code)); return; }
    await load(); location.hash = "#fac"; setTimeout(() => alertBox("消しました"), 50);
  }

  function route(id) {
    if (F.map) { F.map.remove(); F.map = null; F.circle = null; F.marker = null; }
    if (!id) { F.edit = null; return drawList(); }
    const f = id === "new" ? newFac() : A.facilities.find(x => x.id === id);
    if (!f) { location.hash = "#fac"; return; }
    F.edit = structuredClone(f); return drawEditor();
  }

  document.addEventListener("input", e => {
    if (A.tab !== "fac") return;
    if (e.target.id === "fxQ") { F.q = e.target.value; $("#fxRows").innerHTML = rows(); }
    if (e.target.id === "fxLL") { const m = e.target.value.match(/(-?\d+(?:\.\d+)?)\s*[,，\s]\s*(-?\d+(?:\.\d+)?)/) || e.target.value.match(/@(-?\d+\.\d+),(-?\d+\.\d+)/); if (m) place(+m[1], +m[2], true); }
    if (e.target.dataset.f === "radius" && F.edit && F.edit.lat != null) { F.edit.radius = +e.target.value || 300; place(F.edit.lat, F.edit.lng, false); }
    if ((e.target.dataset.f === "name" || e.target.dataset.f === "addr") && F.edit) { const a = $("#fxGmap"); if (a) a.href = "https://www.google.com/maps/search/?api=1&query=" + encodeURIComponent(($("[data-f=name]").value || "") + " " + ($("[data-f=addr]").value || "")); }
  });
  document.addEventListener("change", e => {
    if (A.tab !== "fac") return;
    if (e.target.id === "fxPref") { F.pref = e.target.value; $("#fxRows").innerHTML = rows(); }
    if (e.target.id === "fxFilter") { F.filter = e.target.value; $("#fxRows").innerHTML = rows(); }
    if (e.target.id === "fxLogo" && e.target.files[0]) makeStamp(e.target.files[0], true).catch(err => alertBox("画像を作れませんでした：" + err.message));
    if (e.target.id === "fxStampFile" && e.target.files[0]) makeStamp(e.target.files[0], false).catch(err => alertBox("画像を作れませんでした：" + err.message));
  });
  document.addEventListener("click", async e => {
    if (A.tab !== "fac") return;
    const t = e.target.closest("button"); if (!t) return;
    if (t.id === "fxGeo") return geocode();
    if (t.id === "fxSave") { t.disabled = true; await save(); t.disabled = false; return; }
    if (t.id === "fxDel") return del();
    if (t.id === "fxStampClear") { readForm(); F.edit.stamp = ""; drawEditor(); }
  });
  return { load, route, cityOf };
})();
