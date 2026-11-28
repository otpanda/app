import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
const source = await readFile(new URL('./extension-session.js', import.meta.url), 'utf8');
const ID='synthetic-extension', BASE=`chrome-extension://${ID}/`;
function surface(worker) {
  const events = new Set();
  const context={ chrome:{runtime:{id:ID,getURL:p=>BASE+p,onMessage:{addListener:f=>events.add(f),removeListener:f=>events.delete(f)},sendMessage:m=>worker(m)}},setTimeout,clearTimeout,Date,Math,WebSocket:class{} };
  vm.createContext(context);vm.runInContext(source,context);
  return {session:context.OTPandaSession,event:(message,sender={id:ID,url:BASE+'background.js'})=>{for(const f of events)f(message,sender);}};
}
test('two extension surfaces: replacement clears old view, initiating surface binds new generation, old reply cannot poison it',async()=>{
  let version='old', release;
  const pending=new Promise(r=>release=r);
  const surfaces=[];
  const worker=async m=>{
    if(m.type==='status')return{ok:true,value:'signed-in',identityVersion:version};
    if(m.type==='read')return pending;
    if(m.type==='signIn'){
      const previous=version;version='new';
      for(const s of surfaces)s.event({type:'otpanda-identity-invalidated',previous,current:version});
      return{ok:true,value:{ok:true},identityVersion:version};
    }
    return {ok:true,value:{},identityVersion:version};
  };
  const a=surface(worker),b=surface(worker);surfaces.push(a,b);
  await Promise.all(surfaces.map(s=>s.session.ready));
  const oldRead=a.session.read('/v1/manage/active-codes').catch(e=>e.message);
  await b.session.start();
  assert.equal(a.session.status(),'idle');assert.equal(b.session.status(),'restored');
  await a.session.start();
  release({ok:false,identityChanged:true,identityVersion:'new'});
  assert.equal(await oldRead,'identity-changed');assert.equal(a.session.status(),'restored');
});
test('sender validation and delayed old invalidation do not clear current generation',async()=>{
  const s=surface(async()=>({ok:true,value:'signed-in',identityVersion:'new'}));await s.session.ready;
  const event={type:'otpanda-identity-invalidated',previous:'new',current:'next'};
  s.event(event,{id:'other',url:BASE+'background.js'});assert.equal(s.session.status(),'restored');
  s.event(event,{id:ID,url:BASE+'index.html'});assert.equal(s.session.status(),'restored');
  s.event({...event,previous:'old'});assert.equal(s.session.status(),'restored');
  s.event(event);assert.equal(s.session.status(),'idle');
});
test('invalidation while initial status is pending cannot restore stale session',async()=>{
  let release;const pending=new Promise(r=>release=r);const s=surface(()=>pending);
  s.event({type:'otpanda-identity-invalidated',previous:'old',current:'new'});
  release({ok:true,value:'signed-in',identityVersion:'old'});await s.session.ready;
  assert.equal(s.session.status(),'idle');
});
test('local logout failure is generic and a late failure cannot disturb newer sign-in',async()=>{
  let release;const held=new Promise(r=>release=r);
  const s=surface(async m=>m.type==='logout'?held:m.type==='signIn'?{ok:true,value:{ok:true},identityVersion:'new'}:{ok:true,value:'signed-in',identityVersion:'old'});
  await s.session.ready;s.session.logout();
  const hints=[];const stop=s.session.realtimeSubscribe(r=>hints.push(r));
  await s.session.start();release({ok:false});await new Promise(r=>setImmediate(r));
  assert.equal(s.session.status(),'restored');assert.equal(hints.includes('logout-failed'),false);stop();
  const failed=surface(async m=>m.type==='logout'?{ok:false}:{ok:true,value:'signed-in',identityVersion:'old'});
  await failed.session.ready;failed.session.logout();const errors=[];const off=failed.session.realtimeSubscribe(r=>errors.push(r));
  await new Promise(r=>setImmediate(r));assert.ok(errors.includes('logout-failed'));assert.equal(failed.session.status(),'idle');off();
});
