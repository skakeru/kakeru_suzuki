/* スタンプラリー設定ページ：ダッシュボード（admin.html の #dash タブ）
   集計は Supabase の RPC admin_dashboard(p_days)（運営だけ・件数だけ）。個人情報は扱わない。
   データがまだ少ないうちは「サンプルを表示」で見た目を確かめられる（画面に「サンプル」と出す）。 */
(function(){
const D={days:30,sample:false,metric:"stamps",data:null,err:"",camp:"",cdata:null,cmetric:"stamps",cq:"",cpref:""};
const RES={ok:"押せた",already:"押印済み",too_far:"施設から遠い",low_accuracy:"位置の精度が低い",too_fast:"移動が速すぎる",daily_limit:"1日の上限",
  bad_qr:"QRが違う",need_qr:"QRが必要",not_in_campaign:"キャンペーン対象外",out_of_period:"期間外",unknown_facility:"施設が不明"};
const METRIC={stamps:"押印数",stampers:"押した人",new_participants:"新しい参加者",new_users:"新しいアカウント"};
const n=v=>Number(v||0).toLocaleString("ja-JP");
const pct=(a,b)=>b?Math.round(a/b*100)+"%":"–";
const md=s=>{const [,m,d]=s.split("-");return +m+"/"+ +d;};

const CSS=`
.dash-kpis{display:grid;grid-template-columns:repeat(auto-fill,minmax(170px,1fr));gap:12px;margin-bottom:14px}
.dash-kpi{background:#fff;border-radius:14px;padding:14px 16px;box-shadow:0 1px 2px rgba(13,43,107,.06)}
.dash-kpi .k{font-size:12px;color:var(--muted);font-weight:700}
.dash-kpi .v{font-size:28px;font-weight:700;color:var(--navy);line-height:1.2;font-variant-numeric:tabular-nums}
.dash-kpi .v small{font-size:13px;color:var(--muted);font-weight:500;margin-left:2px}
.dash-kpi .s{font-size:12px;color:var(--muted)}
.dash-grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:14px}
.dash-grid .card{margin:0}
@media (max-width:860px){.dash-grid{grid-template-columns:minmax(0,1fr)}}
.dash-seg{display:inline-flex;background:var(--bg);border-radius:999px;padding:3px;gap:2px;flex-wrap:wrap}
.dash-seg button{font:inherit;font-size:12px;font-weight:700;border:0;background:none;color:var(--muted);padding:4px 12px;border-radius:999px;cursor:pointer}
.dash-seg button.on{background:#fff;color:var(--navy);box-shadow:0 1px 2px rgba(13,43,107,.12)}
.dash-chart{position:relative}
.dash-chart svg{display:block;width:100%;height:auto;overflow:visible}
.dash-chart .hit{fill:transparent;cursor:default}
.dash-chart .hit:hover+.bar,.dash-chart g:hover .bar{fill:#23407F}
.dash-tip{position:fixed;pointer-events:none;background:var(--ink);color:#fff;font-size:12px;line-height:1.5;padding:6px 10px;border-radius:8px;z-index:50;white-space:nowrap;display:none}
.dash-hb{display:grid;grid-template-columns:minmax(0,1fr) 120px 56px;gap:4px 10px;align-items:center;font-size:13px}
.dash-hb .nm{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.dash-hb .nm .muted{font-size:11px;margin-left:4px}
.dash-hb .tr{height:10px;background:var(--bg);border-radius:4px;overflow:hidden}
.dash-hb .tr i{display:block;height:100%;background:var(--navy);border-radius:0 4px 4px 0;min-width:2px}
.dash-hb .nv{text-align:right;font-variant-numeric:tabular-nums;font-weight:700}
.dash-sample{background:#FFF3DC;color:#8A5A00;font-weight:700;border-radius:10px;padding:8px 12px;margin-bottom:12px;font-size:13px}
.dash-num{text-align:right;font-variant-numeric:tabular-nums}
`;
function ensureCSS(){ if(document.getElementById("dashCSS")) return; const s=document.createElement("style"); s.id="dashCSS"; s.textContent=CSS; document.head.appendChild(s); }
function tip(){ let t=document.getElementById("dashTip"); if(!t){ t=document.createElement("div"); t.id="dashTip"; t.className="dash-tip"; document.body.appendChild(t);} return t; }

async function load(){
  D.err="";
  if(D.camp) return loadCamp();
  if(D.sample){ D.data=sample(D.days); return; }
  const {data,error}=await A.client.rpc("admin_dashboard",{p_days:D.days});
  if(error){ D.data=null; D.err=/admin_dashboard/.test(error.message)?"集計用の関数（admin_dashboard）がまだ本番に入っていません。supabase/migrations/2026-12-05-admin-dashboard.sql を実行してください。":error.message; return; }
  if(!data){ D.data=null; D.err="運営メンバーだけが見られます。"; return; }
  D.data=data;
}

window.drawDash=async function(){
  ensureCSS();
  if(A.scoped&&!(A.allCamps||[]).some(c=>c.id===D.camp)) D.camp=((A.allCamps||[])[0]||{}).id||"";   // 担当キャンペーンだけの運営は全体の集計を見られない
  $("#main").innerHTML=`<div class="card">集計しています…</div>`;
  await load(); render();
};

function render(){
  const x=D.data;
  const head=`<div class="card"><div class="row" style="justify-content:space-between">
    <div><h2 style="margin:0">ダッシュボード</h2><div class="small muted">${D.camp?(D.cdata?`集計：${fmt(D.cdata.generated_at)}（日本時間・キャンペーンの開始日から）`:""):x?`集計：${fmt(x.generated_at)}（日本時間・日ごとの値は直近${x.days}日）`:""}</div></div>
    <div class="row" style="gap:8px;align-items:center">
      <select id="dashCamp" aria-label="キャンペーン">${A.scoped?"":`<option value="">全体（すべてのスタンプ）</option>`}${(A.allCamps||[]).map(c=>`<option value="${esc(c.id)}" ${c.id===D.camp?"selected":""}>キャンペーン：${esc(c.name)}</option>`).join("")}</select>
      ${D.camp?"":`<div class="dash-seg" role="group" aria-label="期間">${[7,30,90].map(d=>`<button data-dash-days="${d}" class="${D.days===d?"on":""}">${d}日</button>`).join("")}</div>`}
      <label class="chk" style="margin:0"><input type="checkbox" id="dashSample" ${D.sample?"checked":""}> サンプルを表示</label>
      <button class="btn line" id="dashReload">更新</button>
    </div></div></div>`;
  if(D.camp){ $("#main").innerHTML=head+(D.sample?`<div class="dash-sample">サンプルデータを表示しています（本番の数字ではありません）。</div>`:"")+campDetail(); bindTips(); return; }
  if(!x){ $("#main").innerHTML=head+`<div class="card msg">${esc(D.err||"読み込めませんでした")}</div>`; return; }
  const u=x.users||{}, p=x.participants||{}, s=x.stamps||{};
  const kpi=(k,v,unit,sub)=>`<div class="dash-kpi"><div class="k">${k}</div><div class="v">${v}<small>${unit}</small></div><div class="s">${sub}</div></div>`;
  $("#main").innerHTML=head
  +(D.sample?`<div class="dash-sample">サンプルデータを表示しています（本番の数字ではありません）。「サンプルを表示」を外すと本番の集計に戻ります。</div>`:"")
  +`<div class="dash-kpis">
    ${kpi("参加者（1つ以上押した人）",n(p.total),"人",`ログイン済み ${n(p.signed_in)}人・匿名 ${n((p.total||0)-(p.signed_in||0))}人`)}
    ${kpi("直近7日に押した人",n(p.active_7d),"人",`今日 ${n(p.active_today)}人`)}
    ${kpi("押印数（合計）",n(s.total),"個",`今日 ${n(s.today)}・7日 ${n(s.last_7d)}・キャンペーン ${n(s.campaign)}`)}
    ${kpi("アカウント",n(u.total),"件",`ログイン済み ${n(u.signed_in)}・匿名 ${n(u.anonymous)}・7日で+${n(u.new_7d)}`)}
    ${kpi("押された施設",n(s.facilities),"施設",`全${n(x.facilities_total)}施設の ${pct(s.facilities,x.facilities_total)}`)}
    ${kpi("1人あたりの押印",p.total?(s.total/p.total).toFixed(1):"–","個","参加者1人の平均")}
  </div>
  <div class="card"><div class="row" style="justify-content:space-between;margin-bottom:8px"><h2 style="margin:0">日別の推移：${METRIC[D.metric]}</h2>
    <div class="dash-seg" role="group" aria-label="指標">${Object.entries(METRIC).map(([k,l])=>`<button data-dash-metric="${k}" class="${D.metric===k?"on":""}">${l}</button>`).join("")}</div></div>
    ${dailyChart(x.daily||[])}</div>
  <div class="dash-grid">
    <div class="card"><h2>キャンペーン別</h2>${campTable(x.campaigns||[])}<p class="small muted" style="margin:6px 0 0">キャンペーン名を押すと、日別・施設別の内訳を見られます。</p></div>
    <div class="card"><h2>1人が押したスタンプの数</h2>${buckets(x.buckets||{},p.total)}
      <h2 style="margin-top:18px">押印の試行（直近${x.days}日・不合格を含む）</h2>${attempts(x.attempts||{})}</div>
    <div class="card"><h2>よく押された施設（上位20）</h2>${hbars((x.top_facilities||[]).map(f=>({name:f.name,sub:f.pref||"",v:f.stamps,tip:`${f.name}（${f.pref||""}）：${n(f.stamps)}個・${n(f.users)}人`})),"個")}</div>
    <div class="card"><h2>都道府県別</h2>${prefTable(x.prefs||[])}</div>
  </div>`;
  bindTips();
}

function dailyChart(rows){
  if(!rows.length) return `<p class="muted">データがありません</p>`;
  const W=900,H=240,L=36,R=8,T=12,B=28, w=W-L-R, h=H-T-B;
  const vals=rows.map(r=>+r[D.metric]||0), max=Math.max(1,...vals);
  const step=Math.pow(10,Math.floor(Math.log10(max))); const nice=[1,2,5,10].map(m=>m*step).find(v=>max/v<=5)||step*10;
  const top=Math.ceil(max/nice)*nice; const bw=w/rows.length, gap=Math.min(4,bw*.25);
  let g="";
  for(let v=0;v<=top;v+=nice){ const y=T+h-(v/top)*h; g+=`<line x1="${L}" x2="${W-R}" y1="${y}" y2="${y}" stroke="#E7EDF4"/><text x="${L-6}" y="${y+4}" text-anchor="end" font-size="11" fill="#66748C">${n(v)}</text>`; }
  const every=Math.ceil(rows.length/10);
  rows.forEach((r,i)=>{ const v=vals[i], bh=v/top*h, x0=L+i*bw+gap/2, bwi=Math.max(1,bw-gap), y=T+h-bh;
    const rr=Math.min(4,bwi/2,bh);
    const path=bh<=0?"":`M${x0},${T+h}V${y+rr}Q${x0},${y} ${x0+rr},${y}H${x0+bwi-rr}Q${x0+bwi},${y} ${x0+bwi},${y+rr}V${T+h}Z`;
    const t=`${r.d}<br>押印数 ${n(r.stamps)}・押した人 ${n(r.stampers)}<br>新しい参加者 ${n(r.new_participants)}・新しいアカウント ${n(r.new_users)}`;
    g+=`<g data-tip="${esc(t)}"><rect class="hit" x="${L+i*bw}" y="${T}" width="${bw}" height="${h}"/>${path?`<path class="bar" d="${path}" fill="#0D2B6B"/>`:""}</g>`;
    if(i%every===0||i===rows.length-1) g+=`<text x="${L+i*bw+bw/2}" y="${H-8}" text-anchor="middle" font-size="11" fill="#66748C">${md(r.d)}</text>`;
  });
  const sum=vals.reduce((a,b)=>a+b,0);
  return `<div class="small muted" style="margin-bottom:4px">期間の合計 <b style="color:var(--ink)">${n(sum)}</b>・1日の最大 <b style="color:var(--ink)">${n(max===1&&!sum?0:Math.max(...vals))}</b></div>
    <div class="dash-chart"><svg viewBox="0 0 ${W} ${H}" role="img" aria-label="日別の${METRIC[D.metric]}">${g}<line x1="${L}" x2="${W-R}" y1="${T+h}" y2="${T+h}" stroke="#B8C4D4"/></svg></div>`;
}
function hbars(items,unit){
  if(!items.length) return `<p class="muted">まだ押されていません</p>`;
  const max=Math.max(1,...items.map(i=>i.v));
  return `<div class="dash-hb">${items.map(i=>`<div class="nm" title="${esc(i.name)}">${esc(i.name)}${i.sub?`<span class="muted">${esc(i.sub)}</span>`:""}</div>
    <div class="tr" data-tip="${esc(i.tip||"")}"><i style="width:${i.v/max*100}%"></i></div><div class="nv">${n(i.v)}<span class="muted small">${unit}</span></div>`).join("")}</div>`;
}
function buckets(b,total){
  const items=[["1","1個"],["2-4","2〜4個"],["5-9","5〜9個"],["10+","10個以上"]].map(([k,l])=>({name:l,v:+b[k]||0,tip:`${l}：${n(b[k])}人（${pct(+b[k]||0,total)}）`}));
  return hbars(items,"人");
}
function attempts(a){
  const items=Object.entries(a).sort((x,y)=>y[1]-x[1]).map(([k,v])=>({name:RES[k]||k,v:+v,tip:`${RES[k]||k}（${k}）：${n(v)}件`}));
  return items.length?hbars(items,"件"):`<p class="muted">期間内の試行はありません</p>`;
}
function campTable(cs){
  if(!cs.length) return `<p class="muted">キャンペーンがありません</p>`;
  return `<div class="tbl"><table><thead><tr><th>キャンペーン</th><th>期間</th><th class="dash-num">施設</th><th class="dash-num">参加者</th><th class="dash-num">押印</th><th class="dash-num">応募</th><th class="dash-num">当選</th></tr></thead><tbody>
    ${cs.map(c=>`<tr><td><a href="#dash" data-dash-camp="${esc(c.id)}">${esc(c.name)}</a>${c.published?"":` <span class="pill draft">下書き</span>`}</td><td>${esc(c.start.replace(/-/g,"/"))}〜${esc(c.end.slice(5).replace("-","/"))}</td>
      <td class="dash-num">${n(c.facilities)}</td><td class="dash-num"><b>${n(c.participants)}</b></td><td class="dash-num">${n(c.stamps)}</td><td class="dash-num">${n(c.entries)}</td><td class="dash-num">${n(c.won)}</td></tr>`).join("")}
  </tbody></table></div>`;
}
function prefTable(ps){
  const rows=ps.filter(p=>p.facilities>0);
  const max=Math.max(1,...rows.map(p=>p.stamps));
  return `<div class="tbl" style="max-height:520px"><table><thead><tr><th>都道府県</th><th class="dash-num">押印</th><th></th><th class="dash-num">参加者</th><th class="dash-num">押された施設</th></tr></thead><tbody>
    ${rows.map(p=>`<tr><td>${esc(p.pref)}</td><td class="dash-num"><b>${n(p.stamps)}</b></td><td style="width:30%"><div class="dash-hb" style="display:block"><div class="tr"><i style="width:${p.stamps/max*100}%"></i></div></div></td>
      <td class="dash-num">${n(p.users)}</td><td class="dash-num">${n(p.stamped_facilities)} / ${n(p.facilities)}</td></tr>`).join("")}
  </tbody></table></div><p class="small muted" style="margin:6px 0 0">参加者は、その都道府県で1つ以上押した人（複数の県で押した人はそれぞれに数える）。</p>`;
}
function bindTips(){
  const t=tip();
  $("#main").querySelectorAll("[data-tip]").forEach(el=>{
    if(!el.dataset.tip) return;
    el.addEventListener("mousemove",e=>{ t.innerHTML=el.dataset.tip; t.style.display="block";
      const r=t.getBoundingClientRect(); let lx=e.clientX+12, ly=e.clientY+12; if(lx+r.width>innerWidth-8) lx=e.clientX-r.width-12; if(ly+r.height>innerHeight-8) ly=e.clientY-r.height-12; t.style.left=lx+"px"; t.style.top=ly+"px"; });
    el.addEventListener("mouseleave",()=>{ t.style.display="none"; });
  });
}

document.addEventListener("click",async e=>{
  if(A.tab!=="dash") return;
  const b=e.target.closest("[data-dash-days],[data-dash-metric],[data-dash-cmetric],[data-dash-camp],[data-dash-csv],#dashReload"); if(!b) return;
  if(b.dataset.dashCamp){ e.preventDefault(); D.camp=b.dataset.dashCamp; window.scrollTo(0,0); $("#main").innerHTML=`<div class="card">集計しています…</div>`; await load(); render(); return; }
  if(b.dataset.dashCmetric){ D.cmetric=b.dataset.dashCmetric; render(); return; }
  if(b.dataset.dashCsv) return campCSV(b.dataset.dashCsv);
  if(b.dataset.dashMetric){ D.metric=b.dataset.dashMetric; render(); return; }
  if(b.dataset.dashDays) D.days=+b.dataset.dashDays;
  tip().style.display="none"; await load(); render();
});
document.addEventListener("change",async e=>{
  if(A.tab!=="dash") return;
  if(e.target.id==="dashCamp"){ D.camp=e.target.value; $("#main").innerHTML=`<div class="card">集計しています…</div>`; await load(); render(); return; }
  if(e.target.id==="dashCpref"){ D.cpref=e.target.value; const el=$("#dashCfac"); if(el) el.innerHTML=campFacRows(); return; }
  if(e.target.id!=="dashSample") return;
  D.sample=e.target.checked; await load(); render();
});

document.addEventListener("input",e=>{
  if(A.tab!=="dash"||e.target.id!=="dashCq") return;
  D.cq=e.target.value; const el=$("#dashCfac"); if(el) el.innerHTML=campFacRows();
});

/* ---- キャンペーン別の内訳（RPC admin_campaign_stats）：日別・施設別・特典の到達/受け取り/応募、CSV ---- */
async function loadCamp(){
  D.cdata=null;
  if(D.sample){ D.cdata=campSample(D.camp); return; }
  const {data,error}=await A.client.rpc("admin_campaign_stats",{p_campaign:D.camp});
  if(error){ D.err=/admin_campaign_stats/.test(error.message)?"キャンペーン別の集計（admin_campaign_stats）がまだ本番に入っていません。supabase/migrations/2026-12-15-bs-feedback.sql を実行してください。":error.message; return; }
  if(!data){ D.err="運営メンバーだけが見られます。"; return; }
  if(data.error){ D.err="キャンペーンが見つかりませんでした。"; return; }
  D.cdata=data;
}
const CMETRIC={stamps:"押印数",participants:"押した人（ユニーク）",new_participants:"新しい参加者"};
const KIND={handout:"受付で手渡し",gift:"全員に発送",lottery:"抽選"};
function campDetail(){
  const x=D.cdata;
  if(!x) return `<div class="card msg">${esc(D.err||"読み込めませんでした")}</div>`;
  const t=x.totals||{}, kpi=(k,v,unit,sub)=>`<div class="dash-kpi"><div class="k">${k}</div><div class="v">${v}<small>${unit}</small></div><div class="s">${sub}</div></div>`;
  const saved=D.metric; D.metric=D.cmetric;
  const chart=dailyChart((x.daily||[]).map(r=>({...r,stampers:r.participants,new_users:0})));
  D.metric=saved;
  const prefs=[...new Set((x.facilities||[]).map(f=>f.pref||"不明"))];
  return `<div class="card"><div class="row" style="justify-content:space-between"><div><h2 style="margin:0">${esc(x.name)}</h2><div class="small muted">${esc(x.start.replace(/-/g,"/"))}〜${esc(x.end.replace(/-/g,"/"))}</div></div>
    <div class="row" style="gap:6px"><button class="btn line" data-dash-csv="daily">日別CSV</button><button class="btn line" data-dash-csv="fac">施設別CSV</button><button class="btn line" data-dash-csv="perks">ステッカー受け取りCSV</button></div></div>
    <p class="small muted" style="margin:6px 0 0">押印数・参加者数のCSVです（個人情報は入りません）。応募者の一覧は「景品の応募」タブのCSVで出せます。</p></div>
  <div class="dash-kpis">
    ${kpi("押印数",n(t.stamps),"個","このキャンペーンで押されたスタンプ")}
    ${kpi("ユニーク参加者",n(t.participants),"人",`ログイン済み ${n(t.signed_in)}人`)}
    ${kpi("押された施設",n(t.stamped_facilities),"施設",`対象${n(t.facilities)}施設の ${pct(t.stamped_facilities,t.facilities)}`)}
    ${kpi("1人あたり",t.participants?(t.stamps/t.participants).toFixed(1):"–","個","参加者1人の平均")}
  </div>
  <div class="card"><h2>特典</h2><div class="tbl"><table><thead><tr><th>必要な数</th><th>特典</th><th>渡し方</th><th class="dash-num">達成した人</th><th class="dash-num">受け取り済み</th><th class="dash-num">応募</th><th class="dash-num">当選</th></tr></thead><tbody>
    ${(x.tiers||[]).map(r=>`<tr><td>${r.n}個</td><td>${esc(r.label)}</td><td>${KIND[r.kind]||esc(r.kind)}</td><td class="dash-num"><b>${n(r.reached)}</b></td><td class="dash-num">${r.kind==="handout"?n(r.perks):"–"}</td><td class="dash-num">${r.kind==="handout"?"–":n(r.entries)}</td><td class="dash-num">${r.kind==="lottery"?n(r.won):"–"}</td></tr>`).join("")||`<tr><td colspan="7" class="muted">特典がありません</td></tr>`}
  </tbody></table></div><p class="small muted" style="margin:6px 0 0">「受け取り済み」は、受付で参加者の画面の「受け渡し済みにする」が押された数です。</p></div>
  <div class="card"><div class="row" style="justify-content:space-between;margin-bottom:8px"><h2 style="margin:0">日別：${CMETRIC[D.cmetric]}</h2>
    <div class="dash-seg" role="group" aria-label="指標">${Object.entries(CMETRIC).map(([k,l])=>`<button data-dash-cmetric="${k}" class="${D.cmetric===k?"on":""}">${l}</button>`).join("")}</div></div>${chart}</div>
  <div class="card"><div class="row" style="justify-content:space-between;margin-bottom:8px"><h2 style="margin:0">施設別（対象${n((x.facilities||[]).length)}施設）</h2>
    <div class="row" style="gap:6px"><select id="dashCpref"><option value="">すべての都道府県</option>${prefs.map(p=>`<option ${p===D.cpref?"selected":""}>${esc(p)}</option>`).join("")}</select><input id="dashCq" placeholder="施設名で探す" value="${esc(D.cq)}" style="width:200px"></div></div>
    <div class="tbl" style="max-height:560px"><table><thead><tr><th>施設</th><th>都道府県</th><th class="dash-num">押印</th><th></th><th class="dash-num">押した人</th><th class="dash-num">受け取り</th></tr></thead><tbody id="dashCfac">${campFacRows()}</tbody></table></div></div>`;
}
function campFacRows(){
  const fs=(D.cdata&&D.cdata.facilities)||[], q=D.cq.trim(), max=Math.max(1,...fs.map(f=>f.stamps));
  const rows=fs.filter(f=>(!D.cpref||(f.pref||"不明")===D.cpref)&&(!q||(f.name+(f.city||"")).includes(q)));
  return rows.map(f=>`<tr><td>${esc(f.name)}</td><td>${esc(f.pref||"")}${esc(f.city||"")}</td><td class="dash-num"><b>${n(f.stamps)}</b></td><td style="width:25%"><div class="dash-hb" style="display:block"><div class="tr"><i style="width:${f.stamps/max*100}%"></i></div></div></td><td class="dash-num">${n(f.participants)}</td><td class="dash-num">${n(f.perks)}</td></tr>`).join("")||`<tr><td colspan="6" class="muted">当てはまる施設はありません</td></tr>`;
}
function dl(name,rows){
  const q=v=>{ let s=String(v??""); if(/^[=+\-@\t\r]/.test(s)) s="'"+s; return /[",\n\r]/.test(s)?`"${s.replace(/"/g,'""')}"`:s; };   // = + - @ で始まる値はExcelで数式にならないよう ' を付ける（CSVインジェクション対策）
  const blob=new Blob(["\ufeff"+rows.map(r=>r.map(q).join(",")).join("\r\n")],{type:"text/csv"});   // Excelで文字化けしないようBOM付き
  const a=document.createElement("a"); a.href=URL.createObjectURL(blob); a.download=name; a.click(); setTimeout(()=>URL.revokeObjectURL(a.href),1000);
}
async function campCSV(kind){
  const x=D.cdata; if(!x) return; const day=new Date().toISOString().slice(0,10);
  if(kind==="daily") return dl(`日別_${x.id}_${day}.csv`,[["日付","押印数","押した人（ユニーク）","新しい参加者"],...(x.daily||[]).map(r=>[r.d,r.stamps,r.participants,r.new_participants]),["合計",x.totals.stamps,x.totals.participants+"（期間のユニーク）",""]]);
  if(kind==="fac") return dl(`施設別_${x.id}_${day}.csv`,[["施設ID","施設名","都道府県","市区町村","押印数","押した人（ユニーク）","ステッカー等の受け取り"],...(x.facilities||[]).map(f=>[f.id,f.name,f.pref,f.city,f.stamps,f.participants,f.perks])]);
  if(kind==="perks"){
    if(D.sample) return alertBox("サンプルでは出せません");
    const {data,error}=await A.client.rpc("admin_perk_list",{p_campaign:x.id});
    if(error) return alertBox("読み込めませんでした："+error.message);
    const lab=Object.fromEntries((x.tiers||[]).map(t=>[t.n,t.label]));
    return dl(`受け取り_${x.id}_${day}.csv`,[["受け取り日時","特典","施設ID","施設名","都道府県","参加者（番号）"],...(data||[]).map(r=>[fmt(r.received_at),`${r.tier_n}個 ${lab[r.tier_n]||""}`,r.facility_id,r.facility,r.pref,r.user])]);
  }
}
function campSample(id){
  const c=(A.allCamps||[]).find(x=>x.id===id)||{}; let seed=11; const rnd=()=>((seed=seed*16807%2147483647)/2147483647);
  const ids=c.facilities==="all"?(A.facilities||[]).map(f=>f.id):(c.facilities||[]);
  const facs=(A.facilities||[]).filter(f=>ids.includes(f.id)).map(f=>{const st=Math.round(rnd()*rnd()*60); return {id:f.id,name:f.name,pref:f.pref,city:f.city,stamps:st,participants:Math.round(st*.95),perks:Math.round(st*.25)};}).sort((a,b)=>b.stamps-a.stamps);
  const daily=[]; const s0=Date.parse(c.start||new Date()); for(let i=0;i<30;i++){ const st=Math.round(20+rnd()*40); daily.push({d:new Date(s0+i*864e5+9*3600e3).toISOString().slice(0,10),stamps:st,participants:Math.round(st*.8),new_participants:Math.round(st*.35)}); }
  const tot=facs.reduce((a,f)=>a+f.stamps,0), part=Math.round(tot/2.7);
  return {generated_at:new Date().toISOString(),id,name:c.name||id,start:(c.start||"").slice(0,10),end:(c.end||"").slice(0,10),
    totals:{stamps:tot,participants:part,signed_in:Math.round(part*.4),stamped_facilities:facs.filter(f=>f.stamps).length,facilities:facs.length},
    daily,facilities:facs,tiers:(c.tiers||[]).map(t=>({n:t.n,label:t.label,kind:t.kind,reached:Math.round(part/Math.sqrt(t.n)),perks:t.kind==="handout"?Math.round(part*.7):0,entries:t.kind==="handout"?0:Math.round(part/t.n),won:t.kind==="lottery"?(t.winners||0):0}))};
}

/* サンプル：実在の施設名・キャンペーン名を使い、数字だけ作る（決まった乱数なので毎回同じ） */
function sample(days){
  let seed=7; const rnd=()=>((seed=seed*16807%2147483647)/2147483647);
  const today=new Date(Date.now()+9*3600e3); const daily=[];
  for(let i=days-1;i>=0;i--){ const d=new Date(today-i*864e5).toISOString().slice(0,10); const wd=new Date(d).getUTCDay(); const base=(wd===0||wd===6?1.6:1)*(1+(days-i)/days);
    const st=Math.round((18+rnd()*14)*base); daily.push({d,stamps:st,stampers:Math.round(st*.8),new_participants:Math.round(st*.3),new_users:Math.round(st*.45)}); }
  const tot=daily.reduce((a,r)=>a+r.stamps,0)+640, part=Math.round(tot/3.4);
  const facs=(A.facilities||[]).filter(f=>!f.pending);
  const top=facs.slice().sort(()=>rnd()-.5).slice(0,20).map((f,i)=>({id:f.id,name:f.name,pref:f.pref,stamps:Math.round(60/(1+i*.35)),users:Math.round(55/(1+i*.35))}));
  const prefCount={}; facs.forEach(f=>{const k=f.pref||"不明"; prefCount[k]=(prefCount[k]||0)+1;});
  const prefs=Object.entries(prefCount).map(([pref,fac])=>{const st=Math.round(fac*(2+rnd()*4)); return {pref,facilities:fac,stamped_facilities:Math.min(fac,Math.round(fac*(.3+rnd()*.5))),stamps:st,users:Math.round(st*.7)};}).sort((a,b)=>b.stamps-a.stamps);
  const camps=(A.allCamps||[]).map((c,i)=>{const pc=Math.round(part*(.12+rnd()*.25)); return {id:c.id,name:c.name,published:c.published!==false,start:(c.start||"").slice(0,10),end:(c.end||"").slice(0,10),
    facilities:c.facilities==="all"?facs.length:(c.facilities||[]).length,participants:pc,stamps:Math.round(pc*2.6),entries:Math.round(pc*.3),won:Math.round(pc*.08)};});
  const last7=daily.slice(-7).reduce((a,r)=>a+r.stamps,0), cst=camps.reduce((a,c)=>a+c.stamps,0);
  return {generated_at:new Date().toISOString(),days,sample:true,
    users:{total:Math.round(part*1.5),anonymous:Math.round(part*.9),signed_in:Math.round(part*.6),new_today:daily.at(-1).new_users,new_7d:daily.slice(-7).reduce((a,r)=>a+r.new_users,0)},
    participants:{total:part,signed_in:Math.round(part*.42),active_7d:Math.round(last7*.7),active_today:daily.at(-1).stampers},
    stamps:{total:tot,regular:tot-cst,campaign:cst,today:daily.at(-1).stamps,last_7d:last7,facilities:Math.round(facs.length*.46)},
    facilities_total:facs.length,daily,buckets:{"1":Math.round(part*.38),"2-4":Math.round(part*.34),"5-9":Math.round(part*.19),"10+":Math.round(part*.09)},
    campaigns:camps,top_facilities:top,prefs,attempts:{ok:Math.round(tot*.4),already:Math.round(tot*.08),too_far:Math.round(tot*.05),low_accuracy:Math.round(tot*.03),bad_qr:4}};
}
})();
