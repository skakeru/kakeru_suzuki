/* RPCのエラーを日本語に：ログイン切れ（権限なし）と、関数が本番に無いときを分ける */
function dbErr(error,missing){
  const m=(error&&error.message)||"";
  if(error&&(error.code==="42501"||/permission denied/.test(m))) return "ログインが切れているか、運営アカウントでログインしていません。マイページで運営のLINEかGoogleでログインし直してから、このページを開き直してください。";
  if(error&&(error.code==="PGRST202"||/Could not find the function/.test(m))) return missing;
  return m;
}
/* スタンプラリー設定ページ：ダッシュボード（admin.html の #dash タブ）
   集計は Supabase の RPC admin_dashboard(p_days)（運営だけ・件数だけ）。個人情報は扱わない。
   データがまだ少ないうちは「サンプルを表示」で見た目を確かめられる（画面に「サンプル」と出す）。 */
(function(){
const D={days:30,sample:false,metric:"stamps",data:null,err:"",camp:"",cdata:null,cmetric:"stamps",cq:"",cpref:"",src:null,srcErr:"",csrc:null,csrcErr:"",rpt:null,link:{src:"instagram",page:"camp",adding:false,msg:""},places:null,placesErr:""};
const RES={ok:"押せた",today:"今日は押印済み",already:"押印済み",too_far:"施設から遠い",low_accuracy:"位置の精度が低い",too_fast:"移動が速すぎる",daily_limit:"1日の上限",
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
  if(D.sample){ D.data=sample(D.days); D.src=srcSample(); D.srcErr=""; return; }
  await loadPlaces();
  loadSrc(null).then(r=>{ D.src=r.data; D.srcErr=r.err; const el=document.getElementById("dashSrcAll"); if(el&&!D.camp) el.innerHTML=srcBlock(D.src,D.srcErr); });
  const {data,error}=await A.client.rpc("admin_dashboard",{p_days:D.days});
  if(error){ D.data=null; D.err=dbErr(error,"集計用の関数（admin_dashboard）がまだ本番に入っていません。supabase/migrations/2026-12-05-admin-dashboard.sql を実行してください。"); return; }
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
    ${x.visits?kpi("来店の記録",n(x.visits.total),"回",`2回目以降 ${n(x.visits.repeat)}回（${n(x.visits.repeaters)}人）・今日 ${n(x.visits.today)}・7日 ${n(x.visits.last_7d)}`):""}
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
    <div class="card"><h2>流入元（全体）</h2><div id="dashSrcAll">${D.src||D.srcErr?srcBlock(D.src,D.srcErr):`<p class="muted">集計しています…</p>`}</div></div>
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
    ${cs.map(c=>`<tr><td><a href="#dash" data-dash-camp="${esc(c.id)}">${esc(c.name)}</a>${c.published||isPublic((A.allCamps||[]).find(x=>x.id===c.id)||{})?"":` <span class="pill draft">下書き</span>`}</td><td>${esc(c.start.replace(/-/g,"/"))}〜${esc(c.end.slice(5).replace("-","/"))}</td>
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
  const b=e.target.closest("[data-dash-days],[data-dash-metric],[data-dash-cmetric],[data-dash-camp],[data-dash-csv],[data-dash-report],[data-dash-link],#dashReload"); if(!b) return;
  if(b.dataset.dashReport) return openReport();
  if(b.dataset.dashLink){ e.preventDefault(); return linkAction(b.dataset.dashLink); }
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
  if(e.target.id==="dashLinkSrc"||e.target.id==="dashLinkPage"){ const v=$("#dashLinkSrc").value; D.link.adding=v==="__new"; if(v!=="__new") D.link.src=v; D.link.page=$("#dashLinkPage").value; D.link.msg=""; redrawLink(); return; }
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
  D.cdata=null; D.csrc=null; D.csrcErr=""; D.rpt=null;
  if(D.sample){ D.cdata=campSample(D.camp); D.csrc=srcSample(); return; }
  const sp=loadSrc(D.camp); await loadPlaces();
  const {data,error}=await A.client.rpc("admin_campaign_stats",{p_campaign:D.camp});
  const sr=await sp; D.csrc=sr.data; D.csrcErr=sr.err;
  if(error){ D.err=dbErr(error,"キャンペーン別の集計（admin_campaign_stats）がまだ本番に入っていません。supabase/migrations/2026-12-15-bs-feedback.sql を実行してください。"); return; }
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
    <div class="row" style="gap:6px"><button class="btn" data-dash-report="1">施設ごとの結果レポート</button><button class="btn line" data-dash-csv="daily">日別CSV</button><button class="btn line" data-dash-csv="fac">施設別CSV</button><button class="btn line" data-dash-csv="perks">ステッカー受け取りCSV</button></div></div>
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
    <div class="tbl" style="max-height:560px"><table><thead><tr><th>施設</th><th>都道府県</th><th class="dash-num">押印</th><th></th><th class="dash-num">押した人</th><th class="dash-num">受け取り</th></tr></thead><tbody id="dashCfac">${campFacRows()}</tbody></table></div></div>
  <div class="dash-grid">
    <div class="card"><h2>流入元（どこから来た人か）</h2>${srcBlock(D.csrc,D.csrcErr)}</div>
    <div class="card"><h2>計測リンクを作る</h2><div id="dashLinkBox">${linkMaker(x)}</div></div>
  </div>`;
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


/* ---- 流入元（RPC admin_source_stats）：どこから来た人か。1人を最初に来た流入元1つで数える ---- */
const SRC={instagram:"Instagram",share:"利用者のシェア",bs:"ブレインスリープさんの告知",poster:"ポスター・チラシ",qr:"施設のQR POP",line:"LINE",x:"X",facebook:"Facebook",
  search:"検索（Google等）",web:"ほかのWebサイト",saucolle:"サウコレ！",direct:"直接（ブックマーク・URL入力など）",other:"その他",unknown:"計測を始める前から使っている人"};
const srcName=k=>{ const p=(D.places||[]).find(x=>x.code===k); return p?p.label:SRC[k]||`計測リンク「${k}」`; };
async function loadSrc(camp){
  try{
    const {data,error}=await A.client.rpc("admin_source_stats",camp?{p_campaign:camp}:{});
    if(error) return {data:null,err:dbErr(error,"流入元の集計（admin_source_stats）がまだ本番に入っていません。supabase/migrations/2026-12-20-sources-facility-report.sql を実行してください。")};
    if(!data) return {data:null,err:"運営メンバーだけが見られます。"};
    return {data,err:""};
  }catch(e){ return {data:null,err:String(e.message||e)}; }
}
function srcBlock(x,err){
  if(!x) return `<p class="muted">${esc(err||"読み込めませんでした")}</p>`;
  const t=x.totals||{}, rows=x.sources||[];
  if(!rows.length) return `<p class="muted">まだ記録がありません。計測リンク（?from=…）や施設のQR POPから開かれると、ここに出ます。</p>`;
  const max=Math.max(1,...rows.map(r=>r.people));
  return `<div class="tbl"><table><thead><tr><th>流入元</th><th class="dash-num">来た人</th><th></th><th class="dash-num">押した人</th><th class="dash-num">押した割合</th><th class="dash-num">応募した人</th></tr></thead><tbody>
    ${rows.map(r=>`<tr><td>${esc(srcName(r.source))}</td><td class="dash-num"><b>${n(r.people)}</b></td><td style="width:22%"><div class="dash-hb" style="display:block"><div class="tr"><i style="width:${r.people/max*100}%"></i></div></div></td>
      <td class="dash-num">${n(r.stamped)}</td><td class="dash-num">${pct(r.stamped,r.people)}</td><td class="dash-num">${n(r.entered)}</td></tr>`).join("")}
  </tbody></table></div>
  <p class="small muted" style="margin:6px 0 0">合計 ${n(t.people)}人（うち流入元が分かる人 ${n(t.measured)}人）。1人を「最初に来た流入元」1つで数えます。「来た人」はアプリを開いた人で、押していない人も入ります。</p>
  ${(x.qr_facilities||[]).length?`<details style="margin-top:8px"><summary class="small" style="cursor:pointer;font-weight:700">施設のQR POPから始めた人（施設別）</summary><div class="tbl" style="max-height:260px"><table><tbody>${x.qr_facilities.map(f=>`<tr><td>${esc(f.name)}</td><td class="dash-num">${n(f.people)}人</td><td class="dash-num muted">うち押した ${n(f.stamped)}人</td></tr>`).join("")}</tbody></table></div></details>`:""}
  ${(x.ref_hosts||[]).length?`<details style="margin-top:6px"><summary class="small" style="cursor:pointer;font-weight:700">参照元のサイト（上位）</summary><div class="small" style="margin-top:4px">${x.ref_hosts.map(h=>`${esc(h.host)}：${n(h.people)}人`).join("<br>")}</div></details>`:""}`;
}
/* 計測リンク：https://rally.hidane.ne.jp/?from=instagram#camp/<ID>。読み込むと流入元が記録され、URLからは消える */
const LINKS=[["instagram","サウコレ！のInstagram（プロフィール・投稿・ストーリー）"],["bs","ブレインスリープさんの告知（サイト・SNS・メール）"],["poster","チラシなどの印刷物（館内ポスターは「QR印刷」の施設ごとのQRを使う）"],["line","LINE"],["x","X"],["web","Webサイト・記事"]];
/* 自分で追加した「載せる場所」（DBの link_sources、運営メンバーで共有）。名前は流入元の集計にも出る */
async function loadPlaces(){
  if(D.sample&&!A.client){ D.places=[]; return; }
  try{
    const {data,error}=await A.client.rpc("admin_link_sources");
    if(error){ D.places=[]; D.placesErr=/admin_link_sources/.test(error.message)?"場所を追加する機能は、本番のSQL（supabase/migrations/2026-12-20-link-sources.sql）を流すと使えます。":error.message; return; }
    D.places=data||[]; D.placesErr="";
  }catch(e){ D.places=[]; D.placesErr=String(e.message||e); }
}
function appBase(){ return location.origin+location.pathname.replace(/admin\.html$/,""); }
function linkURL(c){
  const code=D.link.src; if(!code||D.link.adding) return "";
  return appBase()+"?from="+encodeURIComponent(code)+(D.link.page==="camp"&&c?"#camp/"+encodeURIComponent(c.id):"");
}
function redrawLink(){ const el=$("#dashLinkBox"); if(el) el.innerHTML=linkMaker(D.cdata); }
function linkMaker(c){
  const mine=D.places||[], isMine=mine.some(p=>p.code===D.link.src);
  return `<div class="row" style="gap:8px;align-items:flex-end">
      <div><label for="dashLinkSrc">どこに載せるか</label><select id="dashLinkSrc">
        <optgroup label="基本">${LINKS.map(([k,l])=>`<option value="${k}" ${!D.link.adding&&D.link.src===k?"selected":""}>${esc(l)}</option>`).join("")}</optgroup>
        ${mine.length?`<optgroup label="追加した場所">${mine.map(p=>`<option value="${esc(p.code)}" ${!D.link.adding&&D.link.src===p.code?"selected":""}>${esc(p.label)}</option>`).join("")}</optgroup>`:""}
        <option value="__new" ${D.link.adding?"selected":""}>＋ 載せる場所を追加する…</option></select></div>
      <div><label for="dashLinkPage">開くページ</label><select id="dashLinkPage"><option value="camp" ${D.link.page==="camp"?"selected":""}>このキャンペーンの画面</option><option value="top" ${D.link.page==="top"?"selected":""}>アプリのトップ</option></select></div>
    </div>
    ${D.link.adding?(D.placesErr?`<p class="small msg" style="margin-top:10px">${esc(D.placesErr)}</p>`:`<div class="row" style="gap:8px;align-items:flex-end;margin-top:10px;padding:10px;border:1px dashed var(--line);border-radius:10px">
        <div style="flex:1;min-width:200px"><label for="dashPlaceLabel">載せる場所の名前</label><input id="dashPlaceLabel" maxlength="60" placeholder="例：サウナ雑誌 2月号の広告" style="width:100%"></div>
        <div><label for="dashPlaceCode">リンクの目印（英数字・空欄なら自動）</label><input id="dashPlaceCode" maxlength="32" placeholder="例：magazine2" style="width:170px"></div>
        <button class="btn" data-dash-link="add">追加する</button></div>`)
      :`<div id="dashLinkOut" style="margin-top:10px">${linkOut(c)}</div>`}
    ${isMine&&!D.link.adding?`<div class="small" style="margin-top:6px"><a href="#dash" data-dash-link="rename">名前を変える</a>　<a href="#dash" data-dash-link="del" style="color:var(--ng)">この場所を一覧から消す</a></div>`:""}
    ${D.link.msg?`<p class="small" style="margin:6px 0 0;color:var(--ok);font-weight:700">${esc(D.link.msg)}</p>`:""}
    <p class="small muted" style="margin:8px 0 0">載せる場所ごとにリンクを分けると、上の「流入元」で比べられます。追加した場所は運営メンバー全員の一覧に出て、流入元の集計にもその名前で出ます。施設のQR POPは自動で「施設のQR POP」として数えるので、リンクは要りません。</p>`;
}
function linkOut(c){
  const u=linkURL(c); if(!u) return "";
  return `<code id="dashLinkURL" style="display:block;padding:8px 10px">${esc(u)}</code>
    <div class="row" style="gap:6px;margin-top:8px"><button class="btn line" data-dash-link="copy">リンクをコピー</button><button class="btn line" data-dash-link="qr">QRコードを保存（PNG）</button></div>`;
}
const PERR={bad_label:"名前を1〜60文字で入れてください",bad_code:"目印は英小文字・数字・-・_ の32文字までにしてください",reserved:"その目印はアプリが自動で使うので、別のものにしてください",not_admin:"運営メンバーだけが追加できます"};
async function placeAction(kind){
  if(kind==="add"){
    const label=$("#dashPlaceLabel").value.trim(), code=$("#dashPlaceCode").value.trim().toLowerCase();
    if(!label) return alertBox("載せる場所の名前を入れてください");
    if(code&&(LINKS.some(l=>l[0]===code)||(D.places||[]).some(p=>p.code===code))) return alertBox("その目印はもう使われています。別の目印にするか、空欄にしてください");
    const {data,error}=await A.client.rpc("admin_save_link_source",{p_label:label,p_code:code||null});
    if(error||!data||!data.ok) return alertBox(error?error.message:(PERR[data&&data.code]||"追加できませんでした"));
    await loadPlaces(); D.link={...D.link,src:data.code,adding:false,msg:`「${label}」を追加しました`}; redrawLink(); return;
  }
  const p=(D.places||[]).find(x=>x.code===D.link.src); if(!p) return;
  if(kind==="rename"){
    const v=prompt("載せる場所の名前",p.label); if(v===null||!v.trim()) return;
    const {data,error}=await A.client.rpc("admin_save_link_source",{p_label:v.trim(),p_code:p.code});
    if(error||!data||!data.ok) return alertBox(error?error.message:(PERR[data&&data.code]||"変えられませんでした"));
    await loadPlaces(); D.link.msg="名前を変えました"; redrawLink(); return;
  }
  if(kind==="del"){
    if(!confirm(`「${p.label}」を一覧から消しますか？\nすでに配ったリンクはそのまま使え、記録も残ります（集計では目印「${p.code}」で表示されます）。`)) return;
    const {error}=await A.client.rpc("admin_delete_link_source",{p_code:p.code}); if(error) return alertBox(error.message);
    await loadPlaces(); D.link={...D.link,src:"instagram",msg:"一覧から消しました"}; redrawLink();
  }
}
function loadQRLib(){
  if(window.qrcode) return Promise.resolve(window.qrcode);
  return new Promise((res,rej)=>{ const s=document.createElement("script"); s.src="https://cdn.jsdelivr.net/npm/qrcode-generator@1.4.4/qrcode.js"; s.integrity="sha384-8FWZA6BGMXhsfO+BLtrJK0We6gg5o1JyO8xQm6peWDEUs17ACA5ziE/NIAkl9z2k"; s.crossOrigin="anonymous"; s.onload=()=>res(window.qrcode); s.onerror=rej; document.head.appendChild(s); });
}
async function linkAction(kind){
  if(["add","rename","del"].includes(kind)) return placeAction(kind);
  const u=linkURL(D.cdata); if(!u) return;
  if(kind==="copy"){ try{ await navigator.clipboard.writeText(u); alertBox("リンクをコピーしました"); }catch(e){ alertBox("コピーできませんでした。表示されているリンクを選んでコピーしてください"); } return; }
  try{
    const qr=(await loadQRLib())(0,"M"); qr.addData(u); qr.make();
    const cells=qr.getModuleCount(), cell=Math.max(8,Math.floor(1024/(cells+8))), size=(cells+8)*cell, cv=document.createElement("canvas"); cv.width=cv.height=size;
    const g=cv.getContext("2d"); g.fillStyle="#fff"; g.fillRect(0,0,size,size); g.fillStyle="#000";
    for(let r=0;r<cells;r++) for(let c=0;c<cells;c++) if(qr.isDark(r,c)) g.fillRect((c+4)*cell,(r+4)*cell,cell,cell);
    const a=document.createElement("a"); a.href=cv.toDataURL("image/png"); a.download=`QR_${D.link.src||"link"}_${(D.cdata&&D.cdata.id)||"top"}.png`; a.click();
  }catch(e){ alertBox("QRコードを作れませんでした："+(e.message||e)); }
}
function srcSample(){
  const s=[["unknown",0],["instagram",420],["qr",310],["bs",180],["poster",95],["direct",60],["line",40],["search",22]];
  const rows=s.filter(r=>r[1]).map(([k,p],i)=>({source:k,people:p,stamped:Math.round(p*(k==="qr"?.92:.38+.05*(i%3))),entered:Math.round(p*(k==="qr"?.3:.12)),stamps:p*2}));
  const facs=(A.facilities||[]).slice(0,8).map((f,i)=>({id:f.id,name:f.name,people:Math.round(60/(1+i*.6)),stamped:Math.round(55/(1+i*.6))}));
  return {sample:true,totals:{people:rows.reduce((a,r)=>a+r.people,0),stamped:rows.reduce((a,r)=>a+r.stamped,0),entered:rows.reduce((a,r)=>a+r.entered,0),measured:rows.reduce((a,r)=>a+r.people,0)},
    sources:rows,qr_facilities:facs,ref_hosts:[{host:"l.instagram.com",people:120},{host:"brain-sleep.com",people:64}]};
}

/* ---- 施設ごとの結果レポート（RPC admin_facility_report）：全体のまとめ＋1施設1ページ。印刷してPDFにし、ブレインスリープさんや各施設に渡す ---- */
const DOW=["月","火","水","木","金","土","日"];
const RPT_CSS=`
body.rpt-on{background:#E9EEF4}
body.rpt-on>*:not(#rpt):not(.dash-tip){display:none!important}
#rpt{font-family:var(--font);color:#13213F}
#rpt .rpt-tools{position:sticky;top:0;z-index:5;background:var(--navy);color:#fff;padding:10px 16px;display:flex;gap:10px;align-items:center;flex-wrap:wrap}
#rpt .rpt-tools select{max-width:340px}
#rpt .rpt-tools .chk{color:#fff!important}
#rpt .rpt-tools .sp{margin-left:auto}
#rpt .rpt-page{width:210mm;min-height:297mm;margin:14px auto;background:#fff;padding:14mm 14mm 12mm;box-shadow:0 2px 10px rgba(13,43,107,.12);display:flex;flex-direction:column;gap:5mm}
#rpt .rpt-hd{border-bottom:2px solid var(--navy);padding-bottom:3mm}
#rpt .rpt-hd .k{font-size:9pt;color:var(--muted);font-weight:700}
#rpt .rpt-hd h1{font-size:18pt;margin:1mm 0 0;color:var(--navy);line-height:1.3}
#rpt .rpt-hd .m{font-size:9pt;color:var(--muted)}
#rpt .rpt-kpis{display:grid;grid-template-columns:repeat(3,1fr);gap:3mm}
#rpt .rpt-kpi{border:1px solid var(--line);border-radius:3mm;padding:3mm 4mm}
#rpt .rpt-kpi .k{font-size:8.5pt;color:var(--muted);font-weight:700}
#rpt .rpt-kpi .v{font-size:20pt;font-weight:700;color:var(--navy);line-height:1.2;font-variant-numeric:tabular-nums}
#rpt .rpt-kpi .v small{font-size:9pt;color:var(--muted);margin-left:1mm}
#rpt .rpt-kpi .s{font-size:8pt;color:var(--muted)}
#rpt h3{font-size:11pt;color:var(--navy);margin:0 0 2mm}
#rpt .rpt-two{display:grid;grid-template-columns:1fr 1fr;gap:5mm}
#rpt table{font-size:8.5pt;white-space:normal}
#rpt th{position:static;white-space:nowrap}
#rpt td,#rpt th{padding:1.2mm 2mm}
#rpt .rpt-note{font-size:7.5pt;color:var(--muted);margin-top:auto;border-top:1px solid var(--line);padding-top:2mm;line-height:1.6}
#rpt svg{display:block;width:100%;height:auto}
@media print{
  body.rpt-on{background:#fff}
  #rpt .rpt-tools{display:none}
  #rpt .rpt-page{margin:0;box-shadow:none;width:auto;min-height:0;height:296mm;page-break-after:always;break-after:page;overflow:hidden}
  @page{size:A4;margin:0}
}`;
async function openReport(){
  if(!D.cdata) return;
  if(!document.getElementById("rptCSS")){ const s=document.createElement("style"); s.id="rptCSS"; s.textContent=RPT_CSS; document.head.appendChild(s); }
  let el=document.getElementById("rpt"); if(!el){ el=document.createElement("div"); el.id="rpt"; document.body.appendChild(el); }
  document.body.classList.add("rpt-on"); window.scrollTo(0,0);
  el.innerHTML=`<div class="rpt-tools"><b>施設ごとの結果レポート</b><span>集計しています…</span><button class="btn line sp" id="rptClose">閉じる</button></div>`;
  if(!D.rpt||D.rpt.id!==D.cdata.id){
    if(D.sample) D.rpt=rptSample(D.cdata);
    else{
      const {data,error}=await A.client.rpc("admin_facility_report",{p_campaign:D.cdata.id});
      if(error||!data||data.error){ el.innerHTML=`<div class="rpt-tools"><b>施設ごとの結果レポート</b><button class="btn line sp" id="rptClose">閉じる</button></div><div class="rpt-page"><p>${esc(error?dbErr(error,"レポート用の集計（admin_facility_report）がまだ本番に入っていません。supabase/migrations/2026-12-20-sources-facility-report.sql を実行してください。"):"読み込めませんでした")}</p></div>`; return; }
      D.rpt=data;
    }
    D.rpt.sel=D.rpt.sel||"all"; D.rpt.zero=false;
  }
  drawReport();
}
function closeReport(){ document.body.classList.remove("rpt-on"); const el=document.getElementById("rpt"); if(el) el.remove(); }
function rptFacs(){
  const r=D.rpt, fs=(r.facilities||[]).slice().sort((a,b)=>b.stamps-a.stamps||a.id.localeCompare(b.id));
  let rank=0,prev=-1; fs.forEach((f,i)=>{ if(f.stamps!==prev){ rank=i+1; prev=f.stamps; } f.rank=rank; });
  return fs;
}
function drawReport(){
  const r=D.rpt, fs=rptFacs(), el=document.getElementById("rpt"); if(!el) return;
  const pages=[];
  const sel=r.sel;
  if(sel==="all"||sel==="summary") pages.push(summaryPage(fs));
  if(sel==="all") fs.filter(f=>r.zero||f.stamps>0).sort((a,b)=>(a.pref||"").localeCompare(b.pref||"","ja")||a.id.localeCompare(b.id)).forEach(f=>pages.push(facPage(f,fs)));
  else if(sel!=="summary"){ const f=fs.find(x=>x.id===sel); if(f) pages.push(facPage(f,fs)); }
  el.innerHTML=`<div class="rpt-tools"><b>施設ごとの結果レポート</b>
    <select id="rptSel" aria-label="出す内容"><option value="all" ${sel==="all"?"selected":""}>全体のまとめ＋全施設（1施設1ページ）</option><option value="summary" ${sel==="summary"?"selected":""}>全体のまとめだけ</option>
      ${fs.slice().sort((a,b)=>(a.pref||"").localeCompare(b.pref||"","ja")||a.id.localeCompare(b.id)).map(f=>`<option value="${esc(f.id)}" ${sel===f.id?"selected":""}>${esc(f.name)}（${esc(f.pref||"")}）</option>`).join("")}</select>
    ${sel==="all"?`<label class="chk" style="margin:0"><input type="checkbox" id="rptZero" ${r.zero?"checked":""}> 押印0の施設も入れる</label>`:""}
    <span class="small">${pages.length}ページ${D.sample?"・サンプル":""}</span>
    <button class="btn line sp" id="rptCSV">施設別CSV</button><button class="btn" id="rptPrint" style="background:#4FC3F7;color:#0D2B6B">印刷・PDFに保存</button><button class="btn line" id="rptClose">閉じる</button></div>
    ${pages.join("")}`;
}
function rptHead(kicker,title){
  const r=D.rpt;
  return `<div class="rpt-hd"><div class="k">${esc(kicker)}</div><h1>${esc(title)}</h1>
    <div class="m">${esc(r.name)}｜期間 ${esc(r.start.replace(/-/g,"/"))}〜${esc(r.end.replace(/-/g,"/"))}｜集計 ${esc(fmt(r.generated_at))}${D.sample?"｜サンプルの数字":""}</div></div>`;
}
const rkpi=(k,v,unit,sub)=>`<div class="rpt-kpi"><div class="k">${k}</div><div class="v">${v}<small>${unit}</small></div><div class="s">${sub||"&nbsp;"}</div></div>`;
function weekLabels(){ const r=D.rpt, s=Date.parse(r.from+"T00:00:00+09:00"); return Array.from({length:r.weeks},(_,i)=>md(new Date(s+i*7*864e5+9*3600e3).toISOString().slice(0,10))+"〜"); }
function bars(vals,labels,opt={}){
  const W=opt.w||600,H=opt.h||150,L=26,R=4,T=14,B=18,w=W-L-R,h=H-T-B, max=Math.max(1,...vals,opt.ref||0);
  const raw=max/4, mag=Math.pow(10,Math.floor(Math.log10(Math.max(1,raw)))), step=Math.max(1,[1,2,5,10].map(m=>m*mag).find(v=>v>=raw)), top=Math.ceil(max/step)*step, bw=w/vals.length, gap=Math.min(6,bw*.25);
  let g="";
  for(let v=0;v<=top;v+=step){ const y=T+h-v/top*h; g+=`<line x1="${L}" x2="${W-R}" y1="${y}" y2="${y}" stroke="#E7EDF4"/><text x="${L-4}" y="${y+3}" text-anchor="end" font-size="9" fill="#66748C">${v}</text>`; }
  const every=Math.ceil(vals.length/(opt.maxLabels||14));
  vals.forEach((v,i)=>{ const bh=v/top*h, x=L+i*bw+gap/2;
    if(bh>0) g+=`<rect x="${x}" y="${T+h-bh}" width="${Math.max(1,bw-gap)}" height="${bh}" rx="1.5" fill="${opt.color||"#0D2B6B"}"/>`;
    if(v>0&&vals.length<=16) g+=`<text x="${x+(bw-gap)/2}" y="${T+h-bh-3}" text-anchor="middle" font-size="8.5" fill="#13213F">${v}</text>`;
    if(i%every===0) g+=`<text x="${L+i*bw+bw/2}" y="${H-5}" text-anchor="middle" font-size="9" fill="#66748C">${esc(labels[i])}</text>`; });
  if(opt.ref){ const y=T+h-opt.ref/top*h; g+=`<line x1="${L}" x2="${W-R}" y1="${y}" y2="${y}" stroke="#E4882B" stroke-dasharray="4 3"/><text x="${W-R}" y="${y-3}" text-anchor="end" font-size="8.5" fill="#B4641A">${esc(opt.refLabel||"")}</text>`; }
  return `<svg viewBox="0 0 ${W} ${H}" role="img">${g}<line x1="${L}" x2="${W-R}" y1="${T+h}" y2="${T+h}" stroke="#B8C4D4"/></svg>`;
}
function summaryPage(fs){
  const r=D.rpt, c=D.cdata||{}, t=c.totals||{}, wk=weekLabels();
  const week=Array.from({length:r.weeks},(_,i)=>fs.reduce((a,f)=>a+((f.weekly||[])[i]||0),0));
  const stamped=fs.filter(f=>f.stamps>0).length, perks=fs.reduce((a,f)=>a+f.perks,0);
  const src=D.csrc&&D.csrc.sources||[];
  const top=fs.filter(f=>f.stamps>0).slice(0,10);
  return `<section class="rpt-page">${rptHead("結果レポート｜全体のまとめ",r.name)}
    <div class="rpt-kpis">
      ${rkpi("押印数",n(t.stamps),"個","このキャンペーンで押されたスタンプ")}
      ${rkpi("参加者",n(t.participants),"人","1つ以上押した人（ユニーク）")}
      ${rkpi("押された施設",n(stamped),"施設",`対象${n(fs.length)}施設の ${pct(stamped,fs.length)}`)}
      ${rkpi("1人あたり",t.participants?(t.stamps/t.participants).toFixed(1):"–",D.rpt.count_by==="visits"?"回":"施設",D.rpt.count_by==="visits"?"参加者1人の来店回数の平均":"参加者1人が回った施設の平均")}
      ${rkpi("特典の受け渡し",n(perks),"件","受付で「受け渡し済み」にした数")}
      ${rkpi("応募",n((c.tiers||[]).reduce((a,x)=>a+(x.kind==="handout"?0:x.entries),0)),"件",(c.tiers||[]).filter(x=>x.kind!=="handout").map(x=>`${x.n}個 ${n(x.entries)}`).join("・"))}
    </div>
    <div><h3>週ごとの押印数（開始日から7日ごと）</h3>${bars(week,wk,{w:640,h:120})}</div>
    <div class="rpt-two">
      <div><h3>押印数の多い施設（上位10）</h3><table><thead><tr><th>順位</th><th>施設</th><th class="dash-num">押印</th><th class="dash-num">ここから始めた人</th></tr></thead><tbody>
        ${top.map(f=>`<tr><td>${f.rank}</td><td>${esc(f.name)}<span class="muted">（${esc(f.pref||"")}）</span></td><td class="dash-num"><b>${n(f.stamps)}</b></td><td class="dash-num">${n(f.first_here)}</td></tr>`).join("")}</tbody></table></div>
      <div><h3>流入元（どこから来た人か）</h3>${src.length?`<table><thead><tr><th>流入元</th><th class="dash-num">来た人</th><th class="dash-num">押した人</th></tr></thead><tbody>
        ${src.map(s=>`<tr><td>${esc(srcName(s.source))}</td><td class="dash-num"><b>${n(s.people)}</b></td><td class="dash-num">${n(s.stamped)}</td></tr>`).join("")}</tbody></table>`:`<p class="muted small">${esc(D.csrcErr||"まだ記録がありません")}</p>`}</div>
    </div>
    <div class="rpt-note">数字はアプリで押されたスタンプなどの件数で、施設の実際の来館者数ではありません。「ここから始めた人」は、このキャンペーンの最初のスタンプをその施設で押した人の数です。流入元は、1人を最初に開いたときの流入元1つで数えています。個人を特定できる情報は含みません。</div></section>`;
}
function facPage(f,fs){
  const r=D.rpt, wk=weekLabels(), n0=fs.length, avg=n0?fs.reduce((a,x)=>a+x.stamps,0)/n0:0;
  const wavg=Array.from({length:r.weeks},(_,i)=>fs.reduce((a,x)=>a+((x.weekly||[])[i]||0),0)/(n0||1));
  const att=Object.entries(f.attempts||{}).filter(([,v])=>v>0).sort((a,b)=>b[1]-a[1]);
  const best=(f.weekly||[]).reduce((b,v,i,a)=>v>a[b]?i:b,0), hourBins=[[6,"6-9時"],[9,"9-12時"],[12,"12-15時"],[15,"15-18時"],[18,"18-21時"],[21,"21-24時"],[0,"0-6時"]];
  const hours=hourBins.map(([s])=>{ const e=s===0?6:s+3; let v=0; for(let h=s;h<e;h++) v+=(f.hours||[])[h]||0; return v; });
  return `<section class="rpt-page">${rptHead("結果レポート｜施設別",f.name)}
    <div class="m small muted" style="margin-top:-3mm">${esc((f.pref||"")+(f.city||""))}</div>
    <div class="rpt-kpis">
      ${rkpi("この施設の押印数",n(f.stamps),"個",`対象施設の平均 ${avg.toFixed(1)}個`)}
      ${rkpi("押印数の順位",f.stamps?f.rank:"–",`位 / ${n(n0)}施設`,f.stamps?"":"期間中の押印はありません")}
      ${rkpi("ここから始めた人",n(f.first_here),"人","キャンペーンの最初の1つをここで押した人")}
      ${rkpi("QR POPから参加した人",n(f.pop_start),"人","この施設のQR POPで初めてアプリを開いた人")}
      ${rkpi("特典の受け渡し",n(f.perks),"件","受付で「受け渡し済み」にした数")}
      ${rkpi(D.rpt.count_by==="visits"?"ここで押した人の来店回数":"ここで押した人が回った施設",f.avg_cards!=null?Number(f.avg_cards).toFixed(1):"–",D.rpt.count_by==="visits"?"回":"施設",D.rpt.count_by==="visits"?"1人あたりの平均（1日1回）":"この施設を含む平均")}
    </div>
    <div><h3>週ごとの押印数（オレンジの線は対象施設の平均）</h3>${bars(f.weekly||[],wk,{w:640,h:150,ref:Math.max(...wavg)>0?+(wavg.reduce((a,b)=>a+b,0)/wavg.length).toFixed(1):0,refLabel:"施設平均（1週）"})}
      ${f.stamps?`<div class="small muted">いちばん多かった週：${esc(wk[best])}（${n((f.weekly||[])[best])}個）</div>`:""}</div>
    <div class="rpt-two">
      <div><h3>曜日別</h3>${bars(f.dow||[],DOW,{w:300,h:130,color:"#2E6FB7"})}</div>
      <div><h3>時間帯別</h3>${bars(hours,hourBins.map(b=>b[1]),{w:300,h:130,color:"#2E6FB7"})}</div>
    </div>
    ${att.length?`<div><h3>QRを読んだが押せなかった件数</h3><div class="small">${att.map(([k,v])=>`${esc(RES[k]||k)} ${n(v)}件`).join("・")}</div><div class="small muted">「QRが違う」が多いときはPOPの貼り替え漏れ、「施設から遠い」が多いときは位置の確認が必要なことがあります。</div></div>`:""}
    <div class="rpt-note">数字はアプリで押されたスタンプなどの件数で、施設の実際の来館者数ではありません（スタンプは1人1施設1つ。来店の回数で貯めるキャンペーンは1人1日1つ）。個人を特定できる情報は含みません。集計：サウナコレクション スタンプラリー</div></section>`;
}
function rptSample(c){
  let seed=5; const rnd=()=>((seed=seed*16807%2147483647)/2147483647);
  const weeks=9; return {sample:true,id:c.id,name:c.name,start:c.start,end:c.end,from:c.start||new Date().toISOString().slice(0,10),weeks,generated_at:new Date().toISOString(),
    facilities:(c.facilities||[]).map(f=>{ const w=Array.from({length:weeks},(_,i)=>Math.round(f.stamps/weeks*(0.5+rnd()+(i===0?.6:0)))); const st=w.reduce((a,b)=>a+b,0);
      return {id:f.id,name:f.name,pref:f.pref,city:f.city,stamps:st,perks:Math.round(st*.3),first_here:Math.round(st*.3),pop_start:Math.round(st*.2),avg_cards:st?+(2+rnd()*3).toFixed(1):null,weekly:w,
        dow:[.10,.09,.10,.11,.15,.24,.21].map(p=>Math.round(st*p)),hours:Array.from({length:24},(_,h)=>h<6?0:Math.round(st*(h>=17&&h<=22?.09:.03))),attempts:st>30?{bad_qr:1,too_far:2}:{}}; })};
}
function rptCSV(){
  const r=D.rpt, fs=rptFacs(), wk=weekLabels(), day=new Date().toISOString().slice(0,10);
  dl(`施設レポート_${r.id}_${day}.csv`,[["順位","施設ID","施設名","都道府県","市区町村","押印数","ここから始めた人","QR POPから参加した人","特典の受け渡し","押した人が回った施設の平均",...DOW.map(d=>d+"曜"),...wk.map(w=>"週 "+w)],
    ...fs.map(f=>[f.stamps?f.rank:"",f.id,f.name,f.pref,f.city,f.stamps,f.first_here,f.pop_start,f.perks,f.avg_cards??"",...(f.dow||[]),...(f.weekly||[])])]);
}
document.addEventListener("click",e=>{
  if(!document.body.classList.contains("rpt-on")) return;
  if(e.target.closest("#rptClose")) return closeReport();
  if(e.target.closest("#rptPrint")) return window.print();
  if(e.target.closest("#rptCSV")) return rptCSV();
});
document.addEventListener("change",e=>{
  if(!D.rpt||!document.body.classList.contains("rpt-on")) return;
  if(e.target.id==="rptSel"){ D.rpt.sel=e.target.value; drawReport(); window.scrollTo(0,0); }
  if(e.target.id==="rptZero"){ D.rpt.zero=e.target.checked; drawReport(); }
});
window.addEventListener("hashchange",()=>{ if(document.body.classList.contains("rpt-on")) closeReport(); });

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
