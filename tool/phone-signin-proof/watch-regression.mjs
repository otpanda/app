// Manual Chromium qualification. Requires Playwright; no production requests are made.
const {chromium}=await import(process.env.PLAYWRIGHT_MODULE ?? 'playwright');
import fs from 'node:fs/promises';
import assert from 'node:assert/strict';
const source=await fs.readFile(new URL('../phone-signin-requester.js',import.meta.url),'utf8');
const browser=await chromium.launch({headless:true});
for(const scenario of ['pending-reconnect','decision-before-ticket','denied','expired','unavailable-recovery']){
 const c=await browser.newContext();
 let state='pending',unavailable=false,tickets=0,statusCalls=0;
 const expires=Date.now()+500000;
 await c.route('https://otpanda.github.io/app/**',r=>r.fulfill({contentType:'text/html',body:'<!doctype html><title>Phone watch regression</title>'}));
 await c.route('https://otpanda-api.abrahammurciano.workers.dev/auth/phone-signin/*',async r=>{
  const path=new URL(r.request().url()).pathname.split('/').pop();
  const headers={'Access-Control-Allow-Origin':'https://otpanda.github.io','Access-Control-Allow-Headers':'content-type','Access-Control-Allow-Methods':'POST'};
  if(r.request().method()==='OPTIONS')return r.fulfill({status:204,headers});
  let out;
  if(path==='begin')out={requestId:'123456789012',rendezvous:'otpda_'+'A'.repeat(55),expiresAt:expires};
  if(path==='status'){statusCalls++;if(unavailable)return r.fulfill({status:503,headers,body:'{}'});out={status:state,expiresAt:expires};}
  if(path==='answer')out={number:'123456',expiresAt:expires};
  if(path==='wait-ticket'){
   tickets++;
   if(scenario==='decision-before-ticket'){state='approved';return r.fulfill({status:401,headers,body:'{}'});}
   out={ticket:'ps1.'+String(tickets).padStart(16,'A')+'.'+'B'.repeat(43),expiresAt:Date.now()+20000};
  }
  return r.fulfill({headers,contentType:'application/json',body:JSON.stringify(out)});
 });
 const p=await c.newPage();await p.goto('https://otpanda.github.io/app/');
 await p.evaluate(()=>{globalThis.sockets=[];globalThis.WebSocket=class{
  constructor(url,protocols){this.protocols=protocols;sockets.push(this);queueMicrotask(()=>this.onopen?.());}
  close(){if(this.closed)return;this.closed=true;queueMicrotask(()=>this.onclose?.());}
 };});
 await p.addScriptTag({content:source});
 await p.evaluate(async()=>{globalThis.requester=OTPandaPhoneRequester.create();await requester.start();globalThis.changes=[];globalThis.stop=requester.watch(x=>changes.push(x.status));});
 if(scenario==='decision-before-ticket'){
  await p.waitForFunction(()=>changes.includes('approved'));assert.equal(tickets,1);assert.equal(await p.evaluate(()=>sockets.length),0);
 }else{
  await p.waitForFunction(()=>sockets.length===1&&changes.includes('pending'));
  if(scenario==='pending-reconnect'){
   await p.evaluate(()=>sockets[0].close());await p.waitForFunction(()=>sockets.length===2);assert.equal(tickets,2);
   const offers=await p.evaluate(()=>sockets.map(x=>x.protocols[1]));assert.notEqual(offers[0],offers[1]);
   state='approved';await p.evaluate(()=>sockets[1].onmessage({data:'{"v":1,"t":"changed"}'}));
   await p.waitForFunction(()=>changes.includes('approved'));
  }else if(scenario==='unavailable-recovery'){
   unavailable=true;await p.evaluate(()=>sockets[0].close());await p.waitForFunction(()=>changes.includes('unavailable'));
   unavailable=false;await p.waitForFunction(()=>sockets.length===2);assert.equal(tickets,2);
   state='approved';await p.evaluate(()=>sockets[1].onmessage({data:'{"v":1,"t":"changed"}'}));await p.waitForFunction(()=>changes.includes('approved'));
  }else{
   state=scenario;await p.evaluate(()=>sockets[0].close());await p.waitForFunction(s=>changes.includes(s),scenario);
  }
 }
 const terminal=state;await p.waitForTimeout(1200);
 const changes=await p.evaluate(()=>changes);assert.equal(changes.at(-1),terminal);assert.equal(changes.filter(x=>x===terminal).length,1);
 await p.evaluate(()=>stop());console.log('PASS',scenario,{tickets,statusCalls,changes});await c.close();
}
await browser.close();
