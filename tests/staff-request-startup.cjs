const assert=require('node:assert/strict');
const http=require('node:http');
const fs=require('node:fs');
const path=require('node:path');
const {chromium}=require('playwright');
const root=path.resolve(__dirname,'..');
const response={
 success:true,counts:{paymentRequests:1,leaveRequests:1,specialRequests:1},
 paymentRequests:[{requestId:1,requestNo:'PAY-TEST',staffId:'SID-TEST',staffName:'Test Staff',currency:'USD',requestedAmount:20,requestedAt:'2026-12-31',items:[{earningType:'SPECIAL_ALLOWANCE',amount:20}]}],
 specialRequests:[{advanceRequestId:2,requestNo:'ADV-TEST',staffId:'SID-TEST',staffName:'Test Staff',salaryMonth:'2026-12',currency:'USD',requestedAmount:10,grossSalary:100}],
 leaveRequests:[{leaveRequestId:3,requestNo:'LEV-TEST',staffId:'SID-TEST',staffName:'Test Staff',leaveFrom:'2027-01-02',leaveTo:'2027-01-02',leaveDays:1}],
};
const shortage={closeId:9,staffName:'Test Staff',saleFrom:'2026-12-29',saleTo:'2026-12-29',location:'Test Location',status:'OPEN',amount:9.72,settled:0,eligible:0,reason:'Test evidence'};
const batch={success:true,count:1,reviews:[{reviewId:5,reviewNo:'BER-TEST',batchId:'BAT-TEST',batchDate:'2026-12-29',salesmanName:'Test Staff',driver1Name:'Test Driver',driver1StaffId:'SID-D',incentiveMode:'SALESPERSON_ASSIGNED',calculation:{netSaleUSD:100,calculatedIncentive:10,invoiceCount:1,incentiveRatePercent:10,calculationReady:true},items:[]}]};
const driver={success:true,count:1,requests:[{allowanceRequestId:6,requestNo:'DAR-TEST',batchId:'BAT-TEST',batchDate:'2026-12-29',driverName:'Test Driver',driverStaffId:'SID-D',driverRole:'DRIVER_1',locationName:'Test Location',issuedQty:5,items:[]}]};
const server=http.createServer((req,res)=>{
 const file=path.join(root,new URL(req.url,'http://localhost').pathname.replace(/^\//,''));
 if(!file.startsWith(root+path.sep)||!fs.existsSync(file)||!fs.statSync(file).isFile()){res.writeHead(404);res.end();return}
 res.setHeader('Content-Type',file.endsWith('.html')?'text/html':file.endsWith('.js')?'application/javascript':'text/css');
 res.end(fs.readFileSync(file));
});
const wait=ms=>new Promise(r=>setTimeout(r,ms));
(async()=>{
 await new Promise(r=>server.listen(0,'127.0.0.1',r));
 const browser=await chromium.launch({headless:true,args:['--no-sandbox']});
 try{
 for(const mode of ['index.html?embed=1&view=staff-request&desktop=1','staff-request-mobile.html?embed=1','staff-request.html?embed=1','staff-request-v2.html?embed=1']){
  const mobile=mode.startsWith('staff-request-mobile');
  const context=await browser.newContext({viewport:mobile?{width:390,height:844}:{width:1400,height:900}});
  await context.addInitScript(()=>localStorage.setItem('BB_SUPABASE_DEV_SESSION_V1',JSON.stringify({access_token:'expired',refresh_token:'refresh-test',expires_at:1})));
  const page=await context.newPage();const errors=[];let refreshes=0,mainReads=0,approvalWrites=0,failShortage=false;
  page.on('pageerror',e=>errors.push(String(e)));
  await page.route('https://*.supabase.co/**',async route=>{
   if(route.request().method()==='OPTIONS'){await route.fulfill({status:204,headers:{'access-control-allow-origin':'*','access-control-allow-methods':'POST,GET,OPTIONS','access-control-allow-headers':'*'}});return;}
   const url=route.request().url();const name=url.split('/').pop().split('?')[0];
   let body,status=200;
   if(url.includes('/auth/v1/token')){refreshes++;await wait(80);body={access_token:'fresh',refresh_token:'fresh-refresh',expires_at:Math.floor(Date.now()/1000)+1800};}
   else if(name==='bb_staff_relation_admin_requests'){mainReads++;await wait(450);body=response;}
   else if(name==='bb_staff_relation_admin_batch_earning_reviews'){await wait(30);body=batch;}
   else if(name==='bb_staff_relation_admin_driver_allowance_requests'){await wait(50);body=driver;}
   else if(name==='bb_cash_shortage_list_v1'){await wait(50);body={shortages:[shortage]};if(failShortage){status=503;body={message:'mock shortage unavailable'}}}
   else if(name==='bb_staff_relation_admin_cash_balances'){body={usdBalance:100,khrBalance:1000000};}
   else if(name==='locations'){body=[];}
   else if(name.includes('decide')||name==='bb_cash_shortage_review_v1'){approvalWrites++;body={success:true};}
   else {body={message:'Unexpected '+name};status=400;}
   await route.fulfill({status,contentType:'application/json',headers:{'access-control-allow-origin':'*'},body:JSON.stringify(body)});
  });
  await page.goto('http://127.0.0.1:'+server.address().port+'/'+mode);
  await page.locator('#main').waitFor({state:'visible'});
  await page.locator('#driverAllowanceRows .review').waitFor({state:'attached'});
  await page.locator('#batchEarningRows .review').waitFor({state:'attached'});
  assert.equal(refreshes,1,'all initial queues must share one refresh');
  assert.equal(await page.locator('script[src*="staff-request-cash-settlement-v1.js"]').count(),1);
  const clickTab=async (desktop,shortcut)=>{
   await page.locator(mobile?'.bb-mr-shortcut[data-target-tab="'+shortcut+'"]':desktop).click();
  };
  await clickTab('#driverAllowanceTab','driverAllowanceTab');
  await page.locator('#driverAllowanceRows .review').click();
  await page.locator('#bbDriverAllowanceModal').waitFor({state:'visible'});
  await page.locator('#bbDaClose').click();
  await clickTab('#batchEarningTab','batchEarningTab');
  await page.locator('#batchEarningRows .review').click();
  await page.locator('#bbBerModal').waitFor({state:'visible'});
  await page.locator('#bbBerClose').click();
  await clickTab('.tab[data-tab="payment"]','payment');
  await page.locator('#paymentRows .review').click();
  await page.locator('#modal').waitFor({state:'visible'});
  await page.locator('#bbActualCashBox:not([hidden])').waitFor({state:'visible'});
  assert.equal(mainReads,1,'Review must reuse the loaded core request');
  await page.locator('#closeBtn').click();
  await clickTab('.tab[data-tab="special"]','special');
  await page.locator('#specialRows .review').click();
  await page.locator('#modal').waitFor({state:'visible'});
  await page.locator('#closeBtn').click();
  await clickTab('.tab[data-tab="leave"]','leave');
  await page.locator('#leaveRows .review').click();
  await page.locator('#modal').waitFor({state:'visible'});
  await page.locator('#closeBtn').click();
  await clickTab('#bbShortageReviewBtn','bbShortageReviewBtn');
  await page.locator('#bbShortageReview[open]').waitFor({state:'visible'});
  await page.locator('#bbShortageReviewRows').getByText('Test Location',{exact:false}).waitFor();
  await page.locator('#bbShortageClose').click();
  await page.locator('#refreshBtn').click();
  await wait(800);
  await clickTab('#driverAllowanceTab','driverAllowanceTab');
  await page.locator('#driverAllowanceRows .review').click();
  await page.locator('#bbDriverAllowanceModal').waitFor({state:'visible'});
  await page.locator('#bbDaClose').click();
  // Failure loading shortage context must block financial approval, not use a legacy fallback.
  failShortage=true;await clickTab('.tab[data-tab="payment"]','payment');
  await page.locator('#paymentRows .review').click();
  await page.getByText('Unable to load payment details',{exact:false}).waitFor();
  await page.locator('#approveBtn').click();
  assert.equal(approvalWrites,0,'No approval write during any review or context error');
  assert.deepEqual(errors,[]);
  await context.close();
  console.log('PASS '+mode+' initial staggered loads, review handlers, shortage visibility, refresh, fail-closed');
 }
 }finally{await browser.close();server.close()}
})().catch(e=>{console.error(e);server.close();process.exit(1)});
