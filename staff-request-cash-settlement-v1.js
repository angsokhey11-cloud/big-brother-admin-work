/* BIG BROTHER — Staff Request Actual Cash Settlement V1
   Final cash payouts must record the physical USD/KHR paid.
   Batch Earning / Driver Allowance approvals are earnings approvals, not payouts. */
(function(){
'use strict';
if(window.BBStaffRequestCashSettlementInitialized)return;
window.BBStaffRequestCashSettlementInitialized=true;

const $=id=>document.getElementById(id);
const clean=v=>String(v==null?'':v).trim();
const num=v=>{const n=Number(v);return Number.isFinite(n)?n:0};

let selected=null;
let requestRow=null;
let balanceLoading=false,eligibleShortages=[],shortageContextLoading=false,shortageContextError='';
const esc=v=>String(v??'').replace(/[&<>"']/g,ch=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[ch]));
const day=v=>{const m=String(v||'').match(/^(\d{4})-(\d{2})-(\d{2})/);return m?m[3]+'-'+['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'][+m[2]-1]+'-'+m[1]:String(v||'')};
const dateRange=r=>day(r.saleFrom)+(r.saleTo&&r.saleTo!==r.saleFrom?' – '+day(r.saleTo):'');

function pageConfig(){
  const source=[...document.scripts].map(s=>s.textContent||'').join('\n');
  const url=(source.match(/const SUPABASE_URL='([^']+)'/)||[])[1]||'';
  const key=(source.match(/const SUPABASE_KEY='([^']+)'/)||[])[1]||'';
  if(!url||!key)throw new Error('Staff Request database configuration was not found.');
  return {url,key};
}

function readSession(){
  try{return JSON.parse(localStorage.getItem('BB_SUPABASE_DEV_SESSION_V1')||'null')}catch(_){return null}
}
function saveSession(v){
  try{
    if(!v){localStorage.removeItem('BB_SUPABASE_DEV_SESSION_V1');return}
    if(!v.expires_at&&v.expires_in)v.expires_at=Math.floor(Date.now()/1000)+Number(v.expires_in);
    localStorage.setItem('BB_SUPABASE_DEV_SESSION_V1',JSON.stringify(v));
  }catch(_){}
}
async function parse(r){
  const t=await r.text();let b={};
  try{b=t?JSON.parse(t):{}}catch(_){b={message:t}}
  if(!r.ok)throw new Error(b.message||b.error_description||b.error||('Supabase request failed ('+r.status+')'));
  return b;
}
async function ensureSession(){
  const cfg=pageConfig();
  let s=readSession();
  if(!s?.access_token)throw new Error('Please sign in to BIG BROTHER Dashboard first.');
  const now=Math.floor(Date.now()/1000);
  if(s.expires_at&&Number(s.expires_at)<now+45){
    if(!s.refresh_token)throw new Error('BIG BROTHER session expired.');
    const r=await fetch(cfg.url+'/auth/v1/token?grant_type=refresh_token',{
      method:'POST',
      headers:{apikey:cfg.key,'Content-Type':'application/json'},
      body:JSON.stringify({refresh_token:s.refresh_token}),
      cache:'no-store'
    });
    s=await parse(r);saveSession(s);
  }
  return s;
}
async function rpc(name,args={}){
  if(window.BBStaffRequestRpc)return window.BBStaffRequestRpc(name,args);
  const cfg=pageConfig();
  let s=await ensureSession();
  async function call(){
    return fetch(cfg.url+'/rest/v1/rpc/'+name,{
      method:'POST',
      headers:{
        apikey:cfg.key,
        Authorization:'Bearer '+s.access_token,
        'Content-Type':'application/json'
      },
      body:JSON.stringify(args),
      cache:'no-store'
    });
  }
  let r=await call();
  if(r.status===401){
    s=await ensureSession();
    r=await call();
  }
  return parse(r);
}

function injectStyles(){
  if($('bbActualCashStyle'))return;
  const s=document.createElement('style');
  s.id='bbActualCashStyle';
  s.textContent=[
    '#bbActualCashBox{margin:2px 0 12px;border:1px solid #cbdced;background:#f5f9fe;border-radius:12px;padding:12px}',
    '#bbActualCashBox[hidden]{display:none}',
    '#bbActualCashBox .bb-ac-head{display:flex;justify-content:space-between;gap:10px;align-items:center;margin-bottom:9px;color:#173f77;font-size:11px;font-weight:900}',
    '#bbActualCashBox .bb-ac-balance{color:#6f8195;font-size:9px;font-weight:800;text-align:right}',
    '#bbActualCashBox .bb-ac-help{margin-top:-2px;color:#6f8195;font-size:9px;line-height:1.45}',
    '#bbActualCashBox .bb-ac-check{margin-top:9px;border:1px solid #c9e7d5;background:#eef9f3;color:#176c4a;border-radius:9px;padding:9px 11px;font-size:10px;font-weight:900}',
    '#bbActualCashBox .bb-ac-check.bad{border-color:#efc5c0;background:#fff2f1;color:#b42318}',
    '@media(max-width:900px){#bbActualCashBox .grid2{grid-template-columns:1fr!important}}'
  ].join('');
  document.head.appendChild(s);
}

function ensureBox(){
  injectStyles();
  let box=$('bbActualCashBox');
  if(box)return box;
  const fields=$('paymentFields');
  if(!fields)return null;
  box=document.createElement('div');
  box.id='bbActualCashBox';
  box.hidden=true;
  box.innerHTML=
    '<div class="bb-ac-head"><span>💵 Real Actual Cash Paid</span><span id="bbActualCashBalance" class="bb-ac-balance">Daily Cash balance loading…</span></div>'+
    '<div class="grid2">'+
      '<div class="field"><label>Actual Cash USD</label><input id="bbActualCashUSD" type="number" min="0" step="0.01" inputmode="decimal" value="0"></div>'+
      '<div class="field"><label>Actual Cash KHR</label><input id="bbActualCashKHR" type="number" min="0" step="100" inputmode="numeric" value="0"></div>'+
    '</div>'+
    '<div class="bb-ac-help">Enter what was physically paid. Use USD only, KHR only, or both. KHR uses the Exchange Rate above. Daily Cash is deducted from the exact currency actually paid.</div>'+
    '<div id="bbActualCashCheck" class="bb-ac-check bad">Enter the real cash payout.</div>';
  fields.appendChild(box);

  $('bbActualCashUSD').addEventListener('input',refreshCheck);
  $('bbActualCashKHR').addEventListener('input',refreshCheck);
  $('exchangeRate')?.addEventListener('input',refreshCheck);
  $('approvedAmount')?.addEventListener('input',refreshCheck);
  $('paymentMethod')?.addEventListener('change',()=>showForMethod(true));

  const rateLabel=$('exchangeRate')?.closest('.field')?.querySelector('label');
  if(rateLabel)rateLabel.textContent='Exchange Rate (KHR per USD)';
  return box;
}

function target(){
  if(!requestRow)return {currency:'USD',amount:0};
  const currency=clean(requestRow.currency||'USD').toUpperCase();
  const amount=selected?.kind==='special'
    ? num($('approvedAmount')?.value)
    : num(requestRow.requestedAmount);
  return {currency,amount:Math.round((amount-(selected?.kind==='payment'?shortageTotal():0))*100)/100};
}
function cash(){
  return {
    usd:Math.max(0,num($('bbActualCashUSD')?.value)),
    khr:Math.max(0,num($('bbActualCashKHR')?.value)),
    rate:Math.max(0,num($('exchangeRate')?.value))
  };
}
function fmt(v,c){
  return c==='KHR'
    ? '៛'+Math.round(num(v)).toLocaleString('en-US')
    : '$'+num(v).toLocaleString('en-US',{minimumFractionDigits:2,maximumFractionDigits:2});
}
function refreshCheck(){
  const box=$('bbActualCashCheck');
  if(!box||$('bbActualCashBox')?.hidden)return;
  const t=target(),a=cash();
  if(a.usd<=0&&a.khr<=0){
    box.textContent='Enter the real cash payout.';
    box.classList.add('bad');
    return;
  }
  if((a.khr>0||(t.currency==='KHR'&&a.usd>0))&&a.rate<=0){
    box.textContent='Enter the KHR per USD exchange rate.';
    box.classList.add('bad');
    return;
  }
  const equivalent=t.currency==='KHR'
    ? a.khr+(a.usd*a.rate)
    : a.usd+(a.khr>0?a.khr/a.rate:0);
  const diff=equivalent-t.amount;
  const tolerance=t.currency==='KHR'?100:0.03;
  const ok=Math.abs(diff)<=tolerance;
  box.classList.toggle('bad',!ok);
  box.textContent=
    'Required '+fmt(t.amount,t.currency)+
    ' · Actual equivalent '+fmt(equivalent,t.currency)+
    ' · Difference '+fmt(diff,t.currency)+
    (ok?' · MATCH':' · DOES NOT MATCH');
}
async function loadBalances(){
  if(balanceLoading)return;
  balanceLoading=true;
  const label=$('bbActualCashBalance');
  if(label)label.textContent='Daily Cash balance loading…';
  try{
    const b=await rpc('bb_staff_relation_admin_cash_balances');
    if(label)label.textContent='Available: $'+num(b.usdBalance).toFixed(2)+' · ៛'+Math.round(num(b.khrBalance)).toLocaleString('en-US');
  }catch(_){
    if(label)label.textContent='Daily Cash balance unavailable';
  }finally{
    balanceLoading=false;
  }
}
function showForMethod(reset=false){
  const box=ensureBox();
  if(!box)return;
  const isCash=clean($('paymentMethod')?.value).toLowerCase()==='cash';
  box.hidden=!isCash;
  if(!isCash)return;
  const t=target();
  if(reset){
    $('bbActualCashUSD').value=t.currency==='USD'?t.amount.toFixed(2):'0';
    $('bbActualCashKHR').value=t.currency==='KHR'?String(Math.round(t.amount)):'0';
  }
  refreshCheck();
  loadBalances();
}
function validate(){
  const t=target(),a=cash();
  if(a.usd<=0&&a.khr<=0)throw new Error('Enter the real actual cash paid in USD and/or KHR.');
  if((a.khr>0||(t.currency==='KHR'&&a.usd>0))&&a.rate<=0)throw new Error('Exchange Rate is required when converting USD and KHR cash.');
  const equivalent=t.currency==='KHR'
    ? a.khr+(a.usd*a.rate)
    : a.usd+(a.khr>0?a.khr/a.rate:0);
  const tolerance=t.currency==='KHR'?100:0.03;
  if(Math.abs(equivalent-t.amount)>tolerance){
    throw new Error('Actual cash does not match the approved payment amount.');
  }
  return a;
}

function selectedShortages(){
 return [...document.querySelectorAll('#bbShortageBox input[data-shortage-index]')].map(el=>({closeId:eligibleShortages[Number(el.dataset.shortageIndex)]?.closeId,amount:Number(el.value||0),max:Number(el.max)})).filter(x=>x.amount!==0);
}
function shortageTotal(){return Math.round(selectedShortages().reduce((sum,x)=>sum+(Number.isFinite(x.amount)?x.amount:0),0)*100)/100}
function renderShortageBox(rows){
 eligibleShortages=rows||[];
 let box=$('bbShortageBox');if(!box){box=document.createElement('div');box.id='bbShortageBox';box.style.cssText='margin:10px 0;padding:12px;border:1px solid #cbdced;border-radius:10px;background:#f5f9fe;color:#173f77';$('paymentFields')?.prepend(box)}
 box.hidden=!(selected?.kind==='payment'&&requestRow?.currency==='USD'&&eligibleShortages.length);
 box.innerHTML=box.hidden?'':'<strong>Cash shortage settlement (optional)</strong><p style="font-size:12px">Only documented authorized recovery is available. Enter the amount to settle; leave at zero for normal payment.</p>'+
 eligibleShortages.map((r,i)=>'<label style="display:flex;gap:8px;align-items:center;justify-content:space-between;margin:8px 0"><span>'+esc(dateRange(r)+' · '+r.location)+' <b>−'+fmt(r.eligible,'USD')+'</b></span><input aria-label="Amount to settle" style="width:95px" type="number" inputmode="decimal" min="0" max="'+num(r.eligible)+'" step="0.01" value="0" data-shortage-index="'+i+'"></label>').join('')+
 '<p id="bbShortageNet" style="font-weight:bold"></p><label style="display:block;font-size:12px"><input type="checkbox" id="bbShortageConfirm"> I verified the documented lawful recovery and actual net payout.</label>';
 const update=()=>{const v=shortageTotal();$('bbShortageNet').textContent='Gross earnings '+fmt(requestRow.requestedAmount,'USD')+' · Settlement −'+fmt(v,'USD')+' · Net payout '+fmt(target().amount,'USD');$('bbShortageConfirm').checked=false;showForMethod(true)};
 box.querySelectorAll('input[data-shortage-index]').forEach(el=>el.addEventListener('input',update));if(!box.hidden)update();
}
function openShortageReview(){
 let dialog=$('bbShortageReview');if(!dialog){
 dialog=document.createElement('dialog');dialog.id='bbShortageReview';dialog.style.cssText='width:min(780px,94vw);max-height:85vh;overflow:auto;border:1px solid #cbdced;border-radius:12px;padding:18px;background:white;color:#163b66;box-shadow:0 12px 50px #15284855';
 dialog.innerHTML='<div style="display:flex;justify-content:space-between;align-items:center"><h3>Cash Shortage Review</h3><button class="btn secondary" id="bbShortageClose">Close</button></div><p>Review evidence and applicable legal authorization before allowing recovery. A cash close does not establish staff liability.</p><div id="bbShortageReviewRows"></div><p id="bbShortageReviewStatus" role="status"></p>';
 document.body.appendChild(dialog);$('bbShortageClose').onclick=()=>dialog.close();
 }
 if(!dialog.open)dialog.showModal();loadShortageReview();
}
async function loadShortageReview(){
 const list=$('bbShortageReviewRows'),status=$('bbShortageReviewStatus');list.textContent='Loading shortages…';status.textContent='';
 try{
 const d=await rpc('bb_cash_shortage_list_v1',{p_staff_id:null});const rows=d.shortages||[];
 list.innerHTML=rows.length?rows.map((r,i)=>'<section style="padding:12px 0;border-top:1px solid #d7e2eb"><div style="display:flex;gap:8px;flex-wrap:wrap;justify-content:space-between"><strong>'+esc(r.staffName)+' · '+esc(dateRange(r)+' · '+r.location)+'</strong><strong>−'+fmt(r.amount,'USD')+'</strong></div><small>'+esc(r.status)+' · Settled '+fmt(r.settled,'USD')+' · Authorized remaining '+fmt(r.eligible,'USD')+'</small><p style="margin:6px 0">'+esc(r.reason)+'</p>'+(['OPEN','ON_HOLD','RECOVERABLE'].includes(r.status)?'<label>Authorized cumulative recovery (USD)<input type="number" min="0" max="'+num(r.amount)+'" step="0.01" value="'+(num(r.settled)+num(r.eligible)).toFixed(2)+'" data-cap="'+i+'" style="display:block;width:120px"></label><label style="display:block;margin-top:6px">Investigation / lawful authorization reference or hold reason<textarea data-basis="'+i+'" rows="2" style="display:block;width:100%;box-sizing:border-box" placeholder="Document evidence and legal authorization">'+esc(r.reviewBasis||'')+'</textarea></label><div style="display:flex;gap:8px;margin-top:8px"><button class="btn secondary" data-hold="'+i+'">Hold</button><button class="btn primary" data-authorize="'+i+'">Authorize recovery</button></div>':'')+'</section>').join(''):'No recorded cash shortages.';
 list.querySelectorAll('[data-hold],[data-authorize]').forEach(btn=>btn.onclick=async()=>{
 const authorize=btn.hasAttribute('data-authorize'),i=Number(authorize?btn.dataset.authorize:btn.dataset.hold),r=rows[i],basis=clean(list.querySelector('[data-basis="'+i+'"]').value),cap=Number(list.querySelector('[data-cap="'+i+'"]').value);
 if(basis.length<5){status.textContent='Document the review and authorization or hold reason.';return}
 if(authorize&&(!Number.isFinite(cap)||cap<=num(r.settled)||cap>num(r.amount))){status.textContent='Enter a valid cumulative amount above settled and at most the shortage.';return}
 if(authorize&&!(window.bbConfirm?await window.bbConfirm('Authorize only the documented lawful recovery amount '+fmt(cap,'USD')+'?',{title:'Authorize recovery',okText:'Authorize',cancelText:'Cancel'}):confirm('Confirm documented lawful recovery?')))return;
 btn.disabled=true;try{await rpc('bb_cash_shortage_review_v1',{p_close_id:r.closeId,p_authorized_usd:authorize?cap:0,p_basis:basis,p_action:authorize?'AUTHORIZE':'HOLD'});await loadShortageReview()}catch(e){status.textContent=e.message;btn.disabled=false}
 });
 }catch(e){list.textContent='Could not load shortages: '+e.message}
}
async function loadRequest(kind,id){
  const d=await rpc('bb_staff_relation_admin_requests',{p_limit:200});
  const list=kind==='special'?(d.specialRequests||[]):(d.paymentRequests||[]);
  return list.find(r=>Number(kind==='special'?r.advanceRequestId:r.requestId)===Number(id))||null;
}

function resetReviewContext(){
  selected=null;requestRow=null;eligibleShortages=[];shortageContextLoading=false;shortageContextError='';
  if($('bbShortageBox')){$('bbShortageBox').hidden=true;$('bbShortageBox').replaceChildren()}
}
async function startReviewContext(kind,id,row){
  resetReviewContext();
  if(!['special','payment'].includes(kind))return;
  const context={kind,id:Number(id)};selected=context;shortageContextLoading=true;
  try{
    // The authoritative list has already loaded this row. Avoid a second list request
    // racing with another approval or the first page refresh.
    const resolved=row||await loadRequest(context.kind,context.id);
    if(selected!==context)return;
    if(!resolved)throw Error('Request is no longer available. Close and refresh.');
    requestRow=resolved;ensureBox();
    if(context.kind==='payment'&&resolved.currency==='USD'){
      const d=await rpc('bb_cash_shortage_list_v1',{p_staff_id:resolved.staffId});
      if(selected!==context)return;
      renderShortageBox((d.shortages||[]).filter(r=>num(r.eligible)>0));
    }
    showForMethod(true);
  }catch(error){
    if(selected!==context)return;
    shortageContextError=error?.message||String(error);
    const status=$('modalStatus');if(status){status.textContent='Unable to load payment details: '+shortageContextError+'. Close and reopen Review to retry.';status.classList.add('error');}
  }finally{if(selected===context)shortageContextLoading=false}
}
document.addEventListener('bb-staff-request-review',event=>{
  const {kind,id,row}=event.detail||{};void startReviewContext(kind,id,row);
});
document.addEventListener('bb-staff-request-closed',resetReviewContext);
// Backward compatibility for cached source pages from before the core review event.
if(!window.BB_STAFF_REQUEST_CORE_BUILD)document.addEventListener('click',event=>{
  const review=event.target.closest?.('.review[data-kind][data-id]');
  if(review)setTimeout(()=>void startReviewContext(clean(review.dataset.kind),review.dataset.id,null),0);
},true);

document.addEventListener('click',async event=>{
  const btn=event.target.closest?.('#approveBtn');
  if(!btn||!selected)return;
  if(shortageContextLoading||shortageContextError||!requestRow){
    event.preventDefault();event.stopImmediatePropagation();
    const status=$('modalStatus');if(status){status.textContent=shortageContextLoading?'Loading payment and shortage details…':'Unable to verify payment details. Close and reopen Review to retry.';status.classList.toggle('error',!shortageContextLoading);}
    return;
  }
  const method=clean($('paymentMethod')?.value),isCash=method.toLowerCase()==='cash',settlements=selected.kind==='payment'?selectedShortages():[];
  if(!isCash&&!settlements.length)return;

  event.preventDefault();
  event.stopPropagation();
  event.stopImmediatePropagation();

  const status=$('modalStatus');
  const oldText=btn.textContent;
  btn.disabled=true;
  btn.textContent='Approving...';
  if(status){status.textContent='';status.classList.remove('error')}

  try{
    if(settlements.length){
      if(settlements.some(x=>!x.closeId||!Number.isFinite(x.amount)||x.amount<=0||x.amount>x.max||Math.abs(x.amount*100-Math.round(x.amount*100))>1e-6)||target().amount<=0)throw Error('Enter valid authorized amounts leaving a positive net payout.');
      if(!$('bbShortageConfirm')?.checked)throw Error('Confirm documented lawful recovery and the actual net payout.');
    }
    const a=isCash?validate():{usd:0,khr:0,rate:num($('exchangeRate')?.value)||1};
    const ref=clean($('referenceNo')?.value)||null;
    const note=clean($('adminNote')?.value)||null;
    let result;

    if(selected.kind==='special'){
      const approved=num($('approvedAmount')?.value);
      if(approved<=0)throw new Error('Approved Amount must be greater than zero.');
      result=await rpc('bb_staff_relation_admin_decide_salary_advance_v2',{
        p_advance_request_id:selected.id,
        p_action:'APPROVE',
        p_approved_amount:approved,
        p_payment_method:method,
        p_exchange_rate:a.rate||1,
        p_actual_cash_usd:a.usd,
        p_actual_cash_khr:a.khr,
        p_reference_no:ref,
        p_admin_note:note
      });
    }else if(settlements.length){
      result=await rpc('bb_staff_relation_admin_decide_payment_v3',{p_request_id:selected.id,p_payment_method:method,p_exchange_rate:a.rate||1,p_actual_cash_usd:a.usd,p_actual_cash_khr:a.khr,p_reference_no:ref,p_admin_note:note,p_shortages:settlements.map(({closeId,amount})=>({closeId,amount})),p_recovery_confirmed:true});
    }else{
      result=await rpc('bb_staff_relation_admin_decide_payment_v2',{
        p_request_id:selected.id,
        p_action:'APPROVE',
        p_payment_method:method,
        p_exchange_rate:a.rate||1,
        p_actual_cash_usd:a.usd,
        p_actual_cash_khr:a.khr,
        p_reference_no:ref,
        p_admin_note:note
      });
    }

    if(status){
      status.textContent=
        (result.requestNo||'Request')+' '+(result.status||'APPROVED')+
        (settlements.length?' · Net paid '+fmt(result.netPaidAmount,'USD')+' · Shortage −'+fmt(result.shortageSettlementUSD,'USD'):' · Cash paid $'+num(result.actualCashUSD).toFixed(2)+' + ៛'+Math.round(num(result.actualCashKHR)).toLocaleString('en-US'));
      status.classList.remove('error');
    }
    await loadBalances();
    setTimeout(()=>{
      const modal=$('modal');
      if(window.BBStaffRequestCloseReview)window.BBStaffRequestCloseReview();
      else{if(modal)modal.hidden=true;resetReviewContext();}
      $('refreshBtn')?.click();
    },700);
  }catch(error){
    if(status){
      status.textContent=error?.message||String(error);
      status.classList.add('error');
    }
  }finally{
    btn.disabled=false;
    btn.textContent=oldText;
  }
},true);

function boot(){
  ensureBox();
  let button=$('bbShortageReviewBtn');
  if(!button){
    const tabs=document.querySelector('.tabs');if(!tabs)return;
    button=document.createElement('button');button.id='bbShortageReviewBtn';button.type='button';button.className='tab bb-shortage-action';button.textContent='Cash Shortages';button.setAttribute('aria-haspopup','dialog');tabs.appendChild(button);
  }
  button.onclick=openShortageReview;
  window.BBStaffRequestCashSettlementReady=true;
}
if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',boot,{once:true});else boot();

window.BB_STAFF_ACTUAL_CASH_BUILD='20270101-review2';
})();
