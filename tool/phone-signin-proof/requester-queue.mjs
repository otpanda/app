// Manual Chromium qualification. Requires Playwright; no production requests are made.
const {chromium}=await import(process.env.PLAYWRIGHT_MODULE ?? 'playwright');
import fs from 'node:fs/promises';
import assert from 'node:assert/strict';
const source=await fs.readFile(new URL('../phone-signin-requester.js',import.meta.url),'utf8');
const browser=await chromium.launch({headless:true});
const c=await browser.newContext();
let holdStatus=false,releaseStatus,enteredStatus;let begins=0,claims=[],key,expires=Date.now()+500000,status='pending';
const token='otpda_'+'A'.repeat(55),id='123456789012';
await c.route('https://otpanda.github.io/app/**',r=>r.fulfill({contentType:'text/html',body:'<!doctype html><title>Isolated phone requester qualification</title><h1>Phone requester qualification</h1>'}));
await c.route('https://otpanda-api.abrahammurciano.workers.dev/auth/phone-signin/*',async r=>{
 const req=r.request(),b=req.postDataJSON(),path=new URL(req.url()).pathname.split('/').pop();
 const headers={'Access-Control-Allow-Origin':'https://otpanda.github.io','Access-Control-Allow-Headers':'content-type','Access-Control-Allow-Methods':'POST'};
 if(req.method()==='OPTIONS')return r.fulfill({status:204,headers});
 let out;
 if(path==='begin'){begins++;key=await crypto.subtle.importKey('jwk',b.request_key_jwk,{name:'ECDSA',namedCurve:'P-256'},false,['verify']);out={requestId:id,rendezvous:token,number:'123456',expiresAt:expires};}
 else{assert.equal(b.request_id,id);assert.equal(await crypto.subtle.verify({name:'ECDSA',hash:'SHA-256'},key,Buffer.from(b.signature,'base64url'),new TextEncoder().encode(JSON.stringify(['otpanda-phone-signin-v1',path,id,b.at]))),true);if(path==='status'){if(holdStatus){enteredStatus?.();await new Promise(resolve=>releaseStatus=resolve);holdStatus=false;}out={status,expiresAt:expires};}if(path==='answer')out={number:'123456',expiresAt:expires};if(path==='claim'){claims.push(b);out={outcome:claims.length===1?'claimed':'existing',kind:'web',exchange:token,exchangeExpiresAt:Date.now()+50000};}}
 await r.fulfill({contentType:'application/json',headers,body:JSON.stringify(out)});
});
let page=await c.newPage();await page.goto('https://otpanda.github.io/app/');await page.addScriptTag({content:source});
const first=await page.evaluate(()=>OTPandaPhoneRequester.create().start());assert.equal(first.number,undefined);
const nonextractable=await page.evaluate(async()=>{const r=indexedDB.open('otpanda-phone-requester-v1');const d=await new Promise(ok=>r.onsuccess=()=>ok(r.result));const q=d.transaction('pending').objectStore('pending').get('active');const p=await new Promise(ok=>q.onsuccess=()=>ok(q.result));try{await crypto.subtle.exportKey('jwk',p.key);return false;}catch{return true;}});assert.equal(nonextractable,true);
await page.close();page=await c.newPage();await page.goto('https://otpanda.github.io/app/');await page.addScriptTag({content:source});
assert.equal((await page.evaluate(()=>OTPandaPhoneRequester.create().resume())).number,'123456');assert.equal(begins,1);
status='approved';assert.equal((await page.evaluate(()=>OTPandaPhoneRequester.create().resume())).status,'approved');
await page.evaluate(()=>{globalThis.terminalChanges=[];globalThis.stop=OTPandaPhoneRequester.create().watch(v=>terminalChanges.push(v.status));});await page.waitForFunction(()=>terminalChanges.includes('approved'));await page.waitForTimeout(1500);assert.deepEqual(await page.evaluate(()=>terminalChanges),['approved']);await page.evaluate(()=>stop());
const renewal=await page.evaluate(async()=>{const p=await OTPandaPhoneRequester.create().exchangeProfile();return {publicKey:p.publicKey,extractable:p.key.extractable};});assert.equal(renewal.extractable,false);
await page.evaluate(()=>OTPandaPhoneRequester.create().claim());await page.reload();await page.addScriptTag({content:source});assert.equal(await page.evaluate(async()=>(await OTPandaPhoneRequester.create().exchangeProfile()).publicKey),renewal.publicKey);await page.evaluate(()=>OTPandaPhoneRequester.create().claim());assert.equal(claims.length,1,'persisted exchange bypasses spent claim after reload');
await page.evaluate(async()=>{const q=indexedDB.open('otpanda-phone-requester-v1');const d=await new Promise(ok=>q.onsuccess=()=>ok(q.result));await new Promise(ok=>{const t=d.transaction('pending','readwrite'),r=t.objectStore('pending').get('active');r.onsuccess=()=>{const p=r.result;delete p.exchange;delete p.exchangeExpiresAt;t.objectStore('pending').put(p,'active');};t.oncomplete=ok;});});
holdStatus=true;const entered=new Promise(resolve=>enteredStatus=resolve);
await page.evaluate(()=>{globalThis.queueRequester=OTPandaPhoneRequester.create();globalThis.statusInFlight=queueRequester.status();});
await entered;
const oldClaims=claims.length;
await page.evaluate(()=>{globalThis.queuedClaim=queueRequester.claim();globalThis.queuedComplete=queueRequester.complete();});
releaseStatus();
const outcome=await page.evaluate(async()=>{await statusInFlight;const grant=await queuedClaim;await queuedComplete;return grant;});
assert.ok(outcome.exchange);assert.equal(claims.length,oldClaims+1,'claim body really ran after deferred status');
assert.equal(await page.evaluate(()=>OTPandaPhoneRequester.create().resume()),null,'queued complete really clears custody');
console.log('PASS actual Chromium IndexedDB nonextractable key, close/reopen recovery, real request-key signatures, approved resume, identical claim retry, explicit completion cleanup');
await browser.close();
