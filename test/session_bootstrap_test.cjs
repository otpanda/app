function streaming(r){if(r&&typeof r.text==='function'&&!r.body){r.body={getReader(){let sent=false;return {async read(){if(sent)return {done:true};sent=true;return {done:false,value:new TextEncoder().encode(await r.text())};},async cancel(){},releaseLock(){}};}};}return r;}
const {test}=require('node:test');const assert=require('node:assert/strict');const vm=require('node:vm');const fs=require('node:fs');const script=fs.readFileSync('tool/session-bootstrap.js','utf8');
const NOW=1800000000000,token='otpda_'+'a'.repeat(55),state='s'.repeat(43);
function env({seedLease,recoveryFactory,sharing=false,hash='',saved,now=NOW,response={access:token,accessExpiresAt:NOW+300000},hint,navigator,fetchImpl,sessionValues=new Map(),events,lib,path='/app/',query=''}={}){let stored=saved,cleaned=false,calls=0;const location={origin:'https://otpanda.github.io',pathname:path,search:query,hash,assign(url){location.assigned=url;}};const hints=new Map(hint?[['otpanda-session-present','yes']]:[]);if(seedLease)hints.set('otpanda.restore.lease.v1',JSON.stringify({owner:seedLease,until:now+15000}));const context={OTPandaRecoveryFactory:recoveryFactory,OTPandaSharingEnabled:sharing,AbortController,setTimeout,clearTimeout,localStorage:{getItem:k=>hints.get(k),setItem:(k,v)=>hints.set(k,v),removeItem:k=>hints.delete(k)},location,history:{replaceState(_s,_t,url){cleaned=true;location.hash=typeof url==='string'&&url.includes('#')?url.slice(url.indexOf('#')):'';}},sessionStorage:{getItem(k){return k==='otpanda.restore.tab.v1'?stored:sessionValues.get(k)??null;},removeItem(k){if(k==='otpanda.restore.tab.v1')stored=undefined;else sessionValues.delete(k);},setItem(k,v){if(k==='otpanda.restore.tab.v1')stored=v;else sessionValues.set(k,v);}},fetch:async(url,options)=>{assert.ok(cleaned);assert.equal(options.credentials,'omit');assert.equal(options.redirect,'error');calls++;return {ok:true,text:async()=>JSON.stringify(response)};},URL,URLSearchParams,TextEncoder,TextDecoder,Uint8Array,atob:s=>Buffer.from(s,'base64').toString('binary'),crypto:require('node:crypto').webcrypto,btoa:s=>Buffer.from(s,'binary').toString('base64'),Date:class extends Date{static now(){return now;}}};if(navigator)context.navigator=navigator;else context.navigator={locks:{request:(_n,f)=>f()}};if(fetchImpl)context.fetch=fetchImpl;let fetchValue=context.fetch;Object.defineProperty(context,'fetch',{get(){return async(...args)=>streaming(await fetchValue(...args));},set(v){fetchValue=v;},enumerable:true,configurable:true});if(events)context.addEventListener=(n,f)=>{events[n]=f;};vm.createContext(context);if(lib){vm.runInContext(fs.readFileSync('tool/native-launch-intent.js','utf8'),context);vm.runInContext(fs.readFileSync('tool/extension-launch-intent.js','utf8'),context);vm.runInContext(fs.readFileSync('tool/desktop-launch-intent.js','utf8'),context);}vm.runInContext(script,context);return {context,get cleaned(){return cleaned;},get stored(){return stored;},get calls(){return calls;}};}
test('callback cleans synchronously before exchange; state consumed and memory access returned',async()=>{const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});assert.ok(e.cleaned);await e.context.OTPandaSession.ready;assert.equal(e.calls,1);assert.equal(e.stored,undefined);assert.equal(e.context.OTPandaSession.status(),'restored');assert.equal(e.context.OTPandaSession.access(),token);e.context.OTPandaSession.clear();assert.equal(e.context.OTPandaSession.access(),undefined);});
test('wrong state duplicates missing pending and future/expired state never exchange',async()=>{for(const change of [{saved:undefined},{hash:'#code='+token+'&state=wrong'},{hash:'#code='+token+'&state='+state+'&state='+state},{now:NOW+300001},{now:NOW-1}]){const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),...change});assert.ok(e.cleaned);await e.context.OTPandaSession.ready;assert.equal(e.calls,0);assert.equal(e.context.OTPandaSession.status(),'sign-in-required');}});
test('invalid response never becomes access; secrets absent from storage',async()=>{const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),response:{access:token,refresh:'bad',accessExpiresAt:NOW+300000}});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.access(),undefined);assert.equal(e.stored,undefined);});
test('logout during exchange cannot resurrect a late access response',async()=>{let release;const e=env({hash:''});const loc=e.context.location;loc.hash='#code='+token+'&state='+state;let stored=JSON.stringify({state,verifier:'v'.repeat(43),created:NOW});e.context.sessionStorage.getItem=()=>stored;e.context.sessionStorage.removeItem=()=>{stored=undefined;};e.context.fetch=()=>new Promise(resolve=>{release=()=>resolve({ok:true,text:async()=>JSON.stringify({access:token,accessExpiresAt:NOW+300000})});});const other=vm.createContext({...e.context,OTPandaSession:undefined});vm.runInContext(script,other);while(!release)await new Promise(r=>setImmediate(r));other.OTPandaSession.clear();release();await other.OTPandaSession.ready;assert.equal(other.OTPandaSession.access(),undefined);assert.equal(other.OTPandaSession.status(),'idle');});

test('clear while PKCE is computing cannot start a late restore navigation',async()=>{const e=env();let release;const native=e.context.crypto;e.context.crypto={getRandomValues:v=>native.getRandomValues(v),subtle:{digest:()=>new Promise(r=>{release=r;})}};const pending=e.context.OTPandaSession.start();e.context.OTPandaSession.clear();release(new Uint8Array(32).buffer);await pending;assert.equal(e.context.location.assigned,undefined);assert.equal(e.stored,undefined);});
test('newer start supersedes an older in-flight PKCE computation',async()=>{const e=env();const waiting=[],native=e.context.crypto;e.context.crypto={getRandomValues:v=>native.getRandomValues(v),subtle:{digest:()=>new Promise(r=>waiting.push(r))}};const first=e.context.OTPandaSession.start(),second=e.context.OTPandaSession.start();waiting[1](new Uint8Array(32).buffer);await second;const winner=e.context.location.assigned,saved=e.stored;waiting[0](new Uint8Array(32).buffer);await first;assert.equal(e.context.location.assigned,winner);assert.equal(e.stored,saved);assert.ok(winner.includes('/auth/restore?'));});
function loginEnv(patch={}){const c={token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',challenge:'A'.repeat(43),timeout:120000,userVerification:'required'},...patch};return env({hash:'#login='+Buffer.from(JSON.stringify(c)).toString('base64url')+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});}
test('login fragment is removed before deliberate passkey prompt; ceremony stays out of storage',async()=>{const e=loginEnv();assert.ok(e.cleaned);await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'passkey-ready');assert.equal(e.calls,0);assert.equal(e.stored,undefined);});
test('wrong RP, weak verification or extra extensions never reach passkey-ready',async()=>{for(const options of [{rpId:'evil.example',challenge:'A'.repeat(43),timeout:120000,userVerification:'required'},{rpId:'otpanda.github.io',challenge:'A'.repeat(43),timeout:120000,userVerification:'preferred'},{rpId:'otpanda.github.io',challenge:'A'.repeat(43),timeout:120000,userVerification:'required',extensions:{appid:'https://evil.example'}}]){const e=loginEnv({options});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'sign-in-required');assert.equal(e.calls,0);}});
function credential(){const b=new Uint8Array([1,2,3]).buffer;return {id:'AQID',rawId:b,type:'public-key',getClientExtensionResults:()=>({}),response:{clientDataJSON:b,authenticatorData:b,signature:b,userHandle:b}};}
test('passkey verification sends no cookies and completion carries only one-use handoff',async()=>{const e=loginEnv();await e.context.OTPandaSession.ready;let calls=0;e.context.navigator={credentials:{get:async options=>{assert.equal(options.publicKey.rpId,'otpanda.github.io');assert.equal(options.publicKey.userVerification,'required');return credential();}}};e.context.fetch=async(url,o)=>{calls++;assert.equal(url,'https://otpanda-api.abrahammurciano.workers.dev/auth/login/verify');assert.equal(o.credentials,'omit');assert.equal(o.redirect,'error');assert.deepEqual(Object.keys(JSON.parse(o.body)).sort(),['response','token']);return {ok:true,text:async()=>JSON.stringify({handoff:token,expiresAt:NOW+60000})};};await e.context.OTPandaSession.passkey();assert.equal(calls,1);assert.equal(e.context.OTPandaSession.status(),'completing');assert.ok(e.context.location.assigned.includes('/auth/login/complete#handoff='));assert.ok(!e.stored.includes(token));});
test('clear during OS prompt prevents late assertion send or completion navigation',async()=>{const e=loginEnv();await e.context.OTPandaSession.ready;let release;e.context.navigator={credentials:{get:()=>new Promise(r=>release=r)}};const pending=e.context.OTPandaSession.passkey();e.context.OTPandaSession.clear();release(credential());await pending;assert.equal(e.context.location.assigned,undefined);assert.equal(e.calls,0);assert.equal(e.stored,undefined);});
test('login start creates only tab PKCE state and canonical navigation',async()=>{const e=env();await e.context.OTPandaSession.start('login');assert.ok(e.context.location.assigned.startsWith('https://otpanda-api.abrahammurciano.workers.dev/auth/login/start?'));assert.ok(!e.stored.includes('refresh'));});
test('access polling before and during passkey prompt never cancels a pending ceremony',async()=>{const e=loginEnv();await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.access(),undefined);assert.equal(e.context.OTPandaSession.status(),'passkey-ready');let release;e.context.navigator={credentials:{get:()=>new Promise(r=>release=r)}};let sent=0;e.context.fetch=async()=>{sent++;return {ok:true,text:async()=>JSON.stringify({handoff:token,expiresAt:NOW+60000})};};const pending=e.context.OTPandaSession.passkey();assert.equal(e.context.OTPandaSession.access(),undefined);assert.equal(e.context.OTPandaSession.status(),'authenticating');release(credential());await pending;assert.equal(sent,1);assert.equal(e.context.OTPandaSession.status(),'completing');});
test('access polling during exchange leaves callback generation intact',async()=>{let release;const e=env();e.context.location.hash='#code='+token+'&state='+state;e.context.sessionStorage.getItem=()=>JSON.stringify({state,verifier:'v'.repeat(43),created:NOW});e.context.fetch=()=>new Promise(r=>release=()=>r({ok:true,text:async()=>JSON.stringify({access:token,accessExpiresAt:NOW+300000})}));const other=vm.createContext({...e.context,OTPandaSession:undefined});vm.runInContext(script,other);assert.equal(other.OTPandaSession.access(),undefined);assert.equal(other.OTPandaSession.status(),'restoring');while(!release)await new Promise(r=>setImmediate(r));release();await other.OTPandaSession.ready;assert.equal(other.OTPandaSession.access(),token);assert.equal(other.OTPandaSession.status(),'restored');});
test('access expiry pauses without pretending the refresh session ended',async()=>{const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.access(),token);e.context.Date={now:()=>NOW+300000};assert.equal(e.context.OTPandaSession.access(),undefined);assert.equal(e.context.OTPandaSession.status(),'session-paused');});
test('read transport allows only management GET with memory bearer and no cookies',async()=>{const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;e.context.fetch=async(url,o)=>{assert.equal(url,'https://otpanda-api.abrahammurciano.workers.dev/v1/manage/entries');assert.equal(o.method,'GET');assert.equal(o.credentials,'omit');assert.equal(o.redirect,'error');assert.equal(o.cache,'no-store');assert.equal(o.headers.Authorization,'Bearer '+token);return {status:200,text:async()=>'{}'};};assert.equal((await e.context.OTPandaSession.read('/v1/manage/entries')).status,200);await assert.rejects(e.context.OTPandaSession.read('/v1/manage/tokens'));});
test('read401 clears invalid access but restores using existing first-party cookie',async()=>{const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;e.context.fetch=async()=>({status:401,text:async()=>'{}'});assert.equal((await e.context.OTPandaSession.read('/v1/manage/session')).status,503);assert.equal(e.context.OTPandaSession.access(),undefined);assert.equal(e.context.OTPandaSession.status(),'restoring');assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');assert.ok(e.context.location.assigned.includes('/auth/restore?'));});
test('late read after clear cannot expose its response',async()=>{const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;let release;e.context.fetch=()=>new Promise(r=>release=()=>r({status:200,text:async()=>'{"secret":"synthetic"}'}));const read=e.context.OTPandaSession.read('/v1/manage/active-codes');while(!release)await new Promise(r=>setImmediate(r));e.context.OTPandaSession.clear();release();assert.equal((await read).body,'{}');});
test('no-access read does not cancel pending passkey work',async()=>{const e=loginEnv();await e.context.OTPandaSession.ready;assert.equal((await e.context.OTPandaSession.read('/v1/manage/session')).status,401);assert.equal(e.context.OTPandaSession.status(),'passkey-ready');e.context.navigator={credentials:{get:async()=>null}};await e.context.OTPandaSession.passkey();assert.equal(e.context.OTPandaSession.status(),'sign-in-required');});

test('server logout cancels pending work and navigates only to first-party confirmation',async()=>{const e=loginEnv();await e.context.OTPandaSession.ready;e.context.OTPandaSession.logout();assert.equal(e.context.location.assigned,'https://otpanda-api.abrahammurciano.workers.dev/auth/device/logout');assert.equal(e.context.OTPandaSession.status(),'idle');assert.equal(e.stored,undefined);await assert.rejects(e.context.OTPandaSession.passkey());});

test('logout rejects late read responses',async()=>{const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;let release;e.context.fetch=()=>new Promise(r=>release=()=>r({status:200,text:async()=>'sensitive'}));const read=e.context.OTPandaSession.read('/v1/manage/active-codes');while(!release)await new Promise(r=>setImmediate(r));e.context.OTPandaSession.logout();release();assert.equal((await read).body,'{}');assert.equal(e.context.OTPandaSession.access(),undefined);});
test('read byte ceiling cancels stream before buffering the complete response',async()=>{const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;let reads=0,cancelled=false,released=false;e.context.fetch=async()=>({status:200,body:{getReader(){return {async read(){reads++;return {done:false,value:new Uint8Array(300000)};},async cancel(){cancelled=true;},releaseLock(){released=true;}};}}});await assert.rejects(e.context.OTPandaSession.read('/v1/manage/entries'));assert.equal(reads,2);assert.equal(cancelled,true);assert.equal(released,true);});
test('oversized content length rejects before opening response body',async()=>{const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;let opened=false;e.context.fetch=async()=>({status:200,headers:{get:()=> '524289'},body:{getReader(){opened=true;throw Error();}}});await assert.rejects(e.context.OTPandaSession.read('/v1/manage/entries'));assert.equal(opened,false);});
test('invalid UTF8 denies and byte count does not use decoded character length',async()=>{const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;let cancelled=false;e.context.fetch=async()=>({status:200,body:{getReader(){return {async read(){return {done:false,value:new Uint8Array([255])};},async cancel(){cancelled=true;},releaseLock(){}};}}});await assert.rejects(e.context.OTPandaSession.read('/v1/manage/entries'));assert.equal(cancelled,true);});

test('private inbox read allowlist is exact and retains GET/no cookies',async()=>{const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;let reads=0;e.context.fetch=async(url,o)=>{reads++;assert.ok(['/v1/manage/sources','/v1/manage/unassigned'].some(p=>url==='https://otpanda-api.abrahammurciano.workers.dev'+p));assert.equal(o.method,'GET');assert.equal(o.credentials,'omit');assert.equal(o.redirect,'error');assert.equal(o.cache,'no-store');assert.equal(o.headers.Authorization,'Bearer '+token);return {status:200,text:async()=>'{}'};};for(const p of ['/v1/manage/sources','/v1/manage/unassigned'])assert.equal((await e.context.OTPandaSession.read(p)).status,200);for(const p of ['/v1/manage/sources?all=1','/v1/manage/unassigned/assign','/v1/manage/sources/phone','https://other.test/v1/manage/unassigned'])await assert.rejects(e.context.OTPandaSession.read(p));assert.equal(reads,2);});
test('organization transport exact methods, payload bounds and no-cookie bearer requests',async()=>{const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;const calls=[];e.context.fetch=async(url,o)=>{calls.push({url,o});return {status:200,text:async()=>'{}'};};await e.context.OTPandaSession.organize('GET','');await e.context.OTPandaSession.organize('PUT','{"revision":0,"document":{"tags":[],"entries":[]}}');await e.context.OTPandaSession.copied('entry',NOW);assert.equal(calls.length,3);for(const c of calls){assert.equal(c.o.credentials,'omit');assert.equal(c.o.redirect,'error');assert.equal(c.o.cache,'no-store');assert.equal(c.o.headers.Authorization,'Bearer '+token);}assert.equal(calls[0].url,'https://otpanda-api.abrahammurciano.workers.dev/v1/manage/organization');assert.equal(calls[0].o.method,'GET');assert.equal(calls[1].o.method,'PUT');assert.equal(calls[2].url,'https://otpanda-api.abrahammurciano.workers.dev/v1/manage/organization-copy');assert.equal(calls[2].o.method,'POST');const receipt=JSON.parse(calls[2].o.body);assert.equal(receipt.entryId,'entry');assert.equal(receipt.createdAt,NOW);assert.match(receipt.receiptId,/^[A-Za-z0-9_-]{43}$/);await assert.rejects(e.context.OTPandaSession.organize('DELETE',''));await assert.rejects(e.context.OTPandaSession.organize('GET','{}'));await assert.rejects(e.context.OTPandaSession.organize('PUT','x'.repeat(131073)));assert.equal(calls.length,3);});
function signupEnv(patch={}){const c={token,expiresAt:NOW+120000,options:{rp:{id:'otpanda.github.io',name:'OTPanda'},user:{id:'YWNjb3VudA',name:'a@example.com',displayName:'a@example.com'},challenge:'A'.repeat(43),pubKeyCredParams:[{type:'public-key',alg:-7},{type:'public-key',alg:-257}],timeout:120000,attestation:'none',excludeCredentials:[],authenticatorSelection:{residentKey:'required',userVerification:'required'},extensions:{credProps:true}},...patch};return env({hash:'#signup='+Buffer.from(JSON.stringify(c)).toString('base64url')+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});}
test('signup fragment clears synchronously and waits for explicit create action',async()=>{const e=signupEnv();assert.ok(e.cleaned);await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'signup-ready');assert.equal(e.calls,0);assert.equal(e.stored,undefined);});
test('signup requires exact RP and mandatory resident verified credential',async()=>{for(const changes of [{rp:{id:'evil.test',name:'OTPanda'}},{authenticatorSelection:{residentKey:'preferred',userVerification:'required'}},{attestation:'direct'},{extensions:{appid:'evil'}}]){const good=signupEnv();await good.context.OTPandaSession.ready;const c={token,expiresAt:NOW+120000,options:{rp:{id:'otpanda.github.io',name:'OTPanda'},user:{id:'YWNjb3VudA',name:'a@example.com',displayName:'a@example.com'},challenge:'A'.repeat(43),pubKeyCredParams:[{type:'public-key',alg:-7},{type:'public-key',alg:-257}],timeout:120000,attestation:'none',excludeCredentials:[],authenticatorSelection:{residentKey:'required',userVerification:'required'},...changes}};const e=signupEnv(c);await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'sign-in-required');}});
test('explicit signup creates credential then verifies without cookies and completes existing protocol',async()=>{const e=signupEnv();await e.context.OTPandaSession.ready;const bytes=new Uint8Array([1,2,3]).buffer;e.context.navigator={credentials:{create:async({publicKey:o})=>{assert.equal(o.rp.id,'otpanda.github.io');assert.equal(o.authenticatorSelection.userVerification,'required');return{id:'AQID',rawId:bytes,type:'public-key',getClientExtensionResults:()=>({credProps:{rk:true}}),response:{clientDataJSON:bytes,attestationObject:bytes,getTransports:()=>['internal']}};}}};e.context.fetch=async(url,o)=>{assert.equal(url,'https://otpanda-api.abrahammurciano.workers.dev/auth/signup/verify');assert.equal(o.credentials,'omit');assert.ok(JSON.parse(o.body).response.response.attestationObject);return{ok:true,text:async()=>JSON.stringify({handoff:token,expiresAt:NOW+60000})};};await e.context.OTPandaSession.passkey();assert.equal(e.context.OTPandaSession.status(),'completing');assert.ok(e.context.location.assigned.includes('/auth/login/complete#handoff='));});
test('session-creating starts carry the self-declared platform report; restore does not',async()=>{
 for(const [mode,path] of [['login','/auth/login/start'],['signup','/auth/signup/start'],['google','/auth/google/start']]){
  const e=env({navigator:{userAgent:'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',locks:{request:(_n,f)=>f()}}});
  await e.context.OTPandaSession.start(mode);
  const u=new URL(e.context.location.assigned);
  assert.ok(u.pathname===path,mode);
  assert.deepEqual(JSON.parse(u.searchParams.get('platform')),{browser:'chrome',os:'windows',name:null},mode);
 }
 for(const [mode,ua,want] of [['login','Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15','safari'],['login','Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1','safari'],['login','Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36','chrome']]){
  const e=env({navigator:{userAgent:ua,locks:{request:(_n,f)=>f()}}});
  await e.context.OTPandaSession.start(mode);
  assert.equal(JSON.parse(new URL(e.context.location.assigned).searchParams.get('platform')).browser,want);
 }
 const android=env({navigator:{userAgent:'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',locks:{request:(_n,f)=>f()}}});
 await android.context.OTPandaSession.start('login');
 assert.equal(JSON.parse(new URL(android.context.location.assigned).searchParams.get('platform')).os,'android');
 const r=env({navigator:{userAgent:'Mozilla/5.0 (X11; CrOS x86_64 14541.0.0) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',locks:{request:(_n,f)=>f()}}});
 await r.context.OTPandaSession.start('restore');
 assert.equal(new URL(r.context.location.assigned).searchParams.has('platform'),false);
 const odd=env({navigator:{locks:{request:(_n,f)=>f()}}});
 await odd.context.OTPandaSession.start('login');
 const p=new URL(odd.context.location.assigned).searchParams.get('platform');
 if(p!==null)assert.deepEqual(JSON.parse(p),{browser:'other',os:'other',name:null});
});
test('app signup bridge fragment carries the platform report',async()=>{
 const e=env({navigator:{userAgent:'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36 Edg/120.0.0.0',locks:{request:(_n,f)=>f()}}});
 await e.context.OTPandaSession.signupEmail('a@example.com',token);
 const u=new URL(e.context.location.assigned);
 assert.equal(u.pathname,'/auth/signup/app');
 assert.equal(u.searchParams.has('platform'),false);
 assert.deepEqual(JSON.parse(new URLSearchParams(u.hash.slice(1)).get('platform')),{browser:'edge',os:'mac',name:null});
});
test('signup navigation uses top-level API start and no mailproof in app storage',async()=>{const e=env();await e.context.OTPandaSession.start('signup');assert.ok(e.context.location.assigned.startsWith('https://otpanda-api.abrahammurciano.workers.dev/auth/signup/start?'));assert.deepEqual(Object.keys(JSON.parse(e.stored)).sort(),['created','state','verifier']);});
test('older authenticator API without getTransports still verifies with an empty optional list',async()=>{const e=signupEnv();await e.context.OTPandaSession.ready;const bytes=new Uint8Array([1]).buffer;e.context.navigator={credentials:{create:async()=>({id:'AQ',rawId:bytes,type:'public-key',getClientExtensionResults:()=>({}),response:{clientDataJSON:bytes,attestationObject:bytes}})}};e.context.fetch=async(url,o)=>{assert.deepEqual(JSON.parse(o.body).response.response.transports,[]);return{ok:true,text:async()=>JSON.stringify({handoff:token,expiresAt:NOW+60000})};};await e.context.OTPandaSession.passkey();assert.equal(e.context.OTPandaSession.status(),'completing');});
test('signup cancellation exposes explicit retry status without keeping ceremony secret',async()=>{const e=signupEnv();await e.context.OTPandaSession.ready;e.context.navigator={credentials:{create:async()=>{throw Error('cancelled');}}};await e.context.OTPandaSession.passkey();assert.equal(e.context.OTPandaSession.status(),'signup-retry-required');assert.equal(e.stored,undefined);});
test('clock skew: device behind within 300 s is accepted, ahead or beyond tolerance exposes check-clock-or-restart without enrollment',async()=>{
  for(const [name,exp,want] of [['device 1 s behind',NOW+121000,'signup-ready'],['device 30 s behind',NOW+150000,'signup-ready'],['device 30 s ahead',NOW+90000,'signup-ready'],['device 300 s behind',NOW+420000,'signup-ready'],['device 130 s ahead',NOW-10000,'check-clock-or-restart'],['exactly expired',NOW,'check-clock-or-restart'],['beyond tolerance',NOW+420001,'check-clock-or-restart']]){
    const e=signupEnv({expiresAt:exp});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),want,name);assert.equal(e.calls,0,name);
  }
});

async function assignmentEnv(){
 const {bundleAssignment}=await import('../tool/build-assignment-host.mjs');
 const e=env();const context={...e.context,OTPandaSession:undefined};
 context.location.hash='#code='+token+'&state='+state;
 context.sessionStorage.getItem=()=>JSON.stringify({state,verifier:'v'.repeat(43),created:NOW});
 vm.createContext(context);vm.runInContext(await bundleAssignment(),context);vm.runInContext(script,context);
 await context.OTPandaSession.ready;return context;
}
const assignmentBegin=()=>({intentId:'intent',token:'ceremony-secret',action:JSON.stringify(['otpanda-assignment',1,'intent','owner','device',1,'source','event','entry',0,'hash',0,0,2,1,true]),expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',challenge:'A'.repeat(43),timeout:120000,userVerification:'required',allowCredentials:[{type:'public-key',id:'AQID'}]},summary:{operation:'assign-code',entryId:'entry',label:'Fixture',accountName:null,serviceId:'fixture',activeRecipients:2,automationRecipients:1,irreversible:true}});
test('opt-in host summary excludes ceremony, no prompt before confirm, one finish',async()=>{
 const c=await assignmentEnv();let prompts=0,writes=0;c.navigator={credentials:{get:async()=>{prompts++;return credential();}}};
 c.fetch=async(url,o)=>streaming(await (async()=>{assert.equal(o.headers.Authorization,'Bearer '+token);assert.equal(o.credentials,'omit');assert.equal(o.redirect,'error');if(url.endsWith('/begin'))return{status:200,text:async()=>JSON.stringify(assignmentBegin())};if(url.endsWith('/finish')){writes++;return{status:200,text:async()=>JSON.stringify({status:'assigned'})};}throw Error('Unexpected request');})());
 const summary=JSON.parse(await c.OTPandaSession.assignmentPrepare(JSON.stringify({sourceId:'source',eventId:'event',entryId:'entry'})));
 assert.equal(summary.activeRecipients,2);assert.equal(summary.token,undefined);assert.equal(prompts,0);assert.equal(writes,0);
 assert.equal(await c.OTPandaSession.assignmentConfirm(),'assigned');assert.equal(prompts,1);assert.equal(writes,1);
 c.OTPandaSession.clear();assert.equal(c.OTPandaSession.assignmentState(),'idle');
});
test('default host assignment unsupported and cannot initiate a request',async()=>{const e=env();assert.equal(e.context.OTPandaSession.assignmentState(),'unsupported');await assert.rejects(()=>e.context.OTPandaSession.assignmentPrepare('{}'));assert.equal(e.calls,0);});
test('opt-in session logout during assignment proof prevents late finish',async()=>{
 const c=await assignmentEnv();let release,writes=0;c.navigator={credentials:{get:()=>new Promise(r=>release=r)}};
 c.fetch=async(url)=>streaming({status:200,text:async()=>{if(url.endsWith('/begin'))return JSON.stringify(assignmentBegin());writes++;return JSON.stringify({status:'assigned'});}});
 await c.OTPandaSession.assignmentPrepare(JSON.stringify({sourceId:'source',eventId:'event',entryId:'entry'}));
 const result=c.OTPandaSession.assignmentConfirm();c.OTPandaSession.logout();release(credential());await result;
 assert.equal(writes,0);assert.equal(c.OTPandaSession.assignmentState(),'idle');assert.equal(c.OTPandaSession.access(),undefined);
});
test('opt-in session logout after submitted finish suppresses late outcome only',async()=>{
 const c=await assignmentEnv();let release,writes=0;c.navigator={credentials:{get:async()=>credential()}};
 c.fetch=async(url)=>{if(url.endsWith('/begin'))return streaming({status:200,text:async()=>JSON.stringify(assignmentBegin())});writes++;return new Promise(r=>release=()=>r(streaming({status:200,text:async()=>JSON.stringify({status:'assigned'})})));};
 await c.OTPandaSession.assignmentPrepare(JSON.stringify({sourceId:'source',eventId:'event',entryId:'entry'}));
 const result=c.OTPandaSession.assignmentConfirm();while(!release)await new Promise(r=>setImmediate(r));c.OTPandaSession.logout();release();await result;
 assert.equal(writes,1);assert.equal(c.OTPandaSession.assignmentState(),'idle');
});

test('app email flow uses fragments for email/proof and stores no proof',async()=>{const e=env();await e.context.OTPandaSession.signupEmail('a@example.com',token);const u=new URL(e.context.location.assigned);assert.equal(u.pathname,'/auth/signup/app');assert.ok(!u.search.includes('example'));assert.ok(u.hash.includes('email_token='));assert.ok(!e.stored.includes(token));assert.equal(JSON.parse(e.stored).email,'a@example.com');});
test('email callback validates state and exposes only app code-entry status',async()=>{const e=env({hash:'#auth=email-sent&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,email:'a@example.com'})});assert.ok(e.cleaned);await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'email-code');assert.equal(e.context.OTPandaSession.email(),'a@example.com');assert.equal(e.calls,0);assert.equal(e.stored,undefined);});
test('unknown app redirect status and duplicate fields fail closed',async()=>{for(const hash of ['#auth=stolen&state='+state,'#auth=email-sent&auth=restart&state='+state]){const e=env({hash,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'sign-in-required');assert.equal(e.calls,0);}});

test('reload hint restores through first-party navigation only, failed restore keeps hint and logout prevents loops',async()=>{const e=env({hint:true});await e.context.OTPandaSession.ready;assert.equal(e.calls,0);assert.match(e.context.location.assigned,/^https:\/\/otpanda-api.*\/auth\/restore\?/);assert.equal(e.context.OTPandaSession.access(),undefined);assert.equal(Object.keys(JSON.parse(e.stored)).sort().join(','),'created,restore,state,verifier');const saved=JSON.parse(e.stored),failed=env({hint:true,hash:'#auth=restart&state='+saved.state,saved:JSON.stringify({...saved,restoreRetried:true})});await failed.context.OTPandaSession.ready;assert.equal(failed.context.localStorage.getItem('otpanda-session-present'),'yes');assert.equal(failed.context.location.assigned,undefined);const ok=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await ok.context.OTPandaSession.ready;assert.equal(ok.context.localStorage.getItem('otpanda-session-present'),'yes');assert.equal(JSON.stringify([...Object.values(ok.context.localStorage)]).includes(token),false);ok.context.OTPandaSession.logout();assert.equal(ok.context.localStorage.getItem('otpanda-session-present'),undefined);});
function flowEnv(key,value){return env({hash:'#'+key+'='+encodeURIComponent(JSON.stringify(value))+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});}
test('protection pending has no access and polling preserves bound state until approved, then fragment-only completion',async()=>{const p={token,pendingId:'match-request',expiresAt:NOW+600000},e=flowEnv('protection',p);await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'extra-verification');assert.equal(e.context.OTPandaSession.pendingLabel(),'');assert.equal(e.context.OTPandaSession.access(),undefined);assert.equal(e.stored,undefined);let approved=false;e.context.fetch=async(url,o)=>{assert.equal(url,'https://otpanda-api.abrahammurciano.workers.dev/auth/google/protection/status');assert.equal(o.headers['X-OTPanda-Pending'],token);assert.equal(o.credentials,'omit');return {ok:true,text:async()=>JSON.stringify({status:approved?'approved':'waiting'})};};assert.equal(await e.context.OTPandaSession.protectionContinue('check'),'waiting');assert.equal(e.context.location.assigned,undefined);approved=true;await e.context.OTPandaSession.protectionContinue('check');assert.equal(e.context.location.assigned,'https://otpanda-api.abrahammurciano.workers.dev/auth/google/protection/complete#token='+token);assert.ok(!e.stored.includes(token));});
test('Google email continuation binds bearer header, typed short code and fragment-only completion',async()=>{const e=flowEnv('google',{email:'one@example.test',kind:'email',token,expiresAt:NOW+600000});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'google-email');assert.equal(e.context.OTPandaSession.email(),'one@example.test');assert.equal(e.context.OTPandaSession.access(),undefined);let calls=[];e.context.fetch=async(url,o)=>{calls.push({url,o});assert.equal(o.headers['X-OTPanda-Continuation'],token);assert.equal(o.credentials,'omit');return{ok:true,text:async()=>'{}'};};await e.context.OTPandaSession.googleContinue('email');await e.context.OTPandaSession.googleContinue('verify-email','ABCD2345');assert.equal(calls.length,2);assert.equal(JSON.parse(calls[1].o.body).emailProof,'ABCD2345');assert.ok(e.context.location.assigned.endsWith('/continue/complete#token='+token));assert.ok(!e.stored.includes(token));});
test('invalid or expired continuation/pending never enables new-flow methods',async()=>{for(const [key,value]of [['protection',{token,pendingId:'id',expiresAt:NOW}],['google',{token,kind:'email',email:'one@example.test',expiresAt:NOW+600001}],['google',{token,kind:'link',email:'one@example.test',expiresAt:NOW+600000,extra:true}]]){const e=flowEnv(key,value);await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'sign-in-required');assert.equal(e.calls,0);assert.equal(e.context.OTPandaSession.access(),undefined);}});
test('signup accepts a dashed short code, carries proof only in fragment and not storage',async()=>{const e=env();await e.context.OTPandaSession.ready;await e.context.OTPandaSession.signupEmail('one@example.test','ABCD-2345');const url=new URL(e.context.location.assigned);assert.equal(url.pathname,'/auth/signup/app');assert.equal(url.searchParams.has('email_token'),false);assert.equal(new URLSearchParams(url.hash.slice(1)).get('email_token'),'ABCD-2345');assert.equal(e.stored.includes('ABCD'),false);});
async function addKeyEnv(){const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;return e;}
function addOptions(){return{token,expiresAt:NOW+120000,options:{rp:{id:'otpanda.github.io',name:'OTPanda'},user:{id:'AQID',name:'a@example.test',displayName:''},challenge:'A'.repeat(43),authenticatorSelection:{userVerification:'required'},excludeCredentials:[{type:'public-key',id:'AQID'}]}};}
test('additional key requires assertion, memory grant and existing credential exclusion',async()=>{const e=await addKeyEnv(),steps=[];let created=0;e.context.navigator={credentials:{get:async()=>credential(),create:async o=>{created++;assert.equal(o.publicKey.excludeCredentials.length,1);assert.equal(o.publicKey.userVerification,undefined);assert.equal(o.publicKey.authenticatorSelection.userVerification,'required');const c=credential();c.response.attestationObject=new Uint8Array([1,2,3]).buffer;return c;}}};e.context.fetch=async(url,o)=>{const step=url.split('/').at(-1);steps.push(step);assert.equal(o.credentials,'omit');assert.equal(o.headers.Authorization,'Bearer '+token);if(step.startsWith('register-'))assert.equal(o.headers['X-OTPanda-Enrollment'],token);const v=step==='verify-begin'?{token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',userVerification:'required',challenge:'A'.repeat(43),allowCredentials:[{id:'AQID'}]}}:step==='verify-finish'?{token,expiresAt:NOW+120000}:step==='register-begin'?addOptions():{status:'registered'};return{ok:true,text:async()=>JSON.stringify(v)};};await e.context.OTPandaSession.addPasskey();assert.equal(created,1);assert.deepEqual(steps,['verify-begin','verify-finish','register-begin','register-finish']);assert.equal(e.stored,undefined);});
test('additional key logout during existing-key prompt cannot submit proof',async()=>{const e=await addKeyEnv();let release,calls=0;e.context.navigator={credentials:{get:()=>new Promise(r=>release=r)}};e.context.fetch=async()=>{calls++;return{ok:true,text:async()=>JSON.stringify({token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',userVerification:'required',challenge:'A'.repeat(43),allowCredentials:[{id:'AQID'}]}})};};const p=e.context.OTPandaSession.addPasskey();while(!release)await new Promise(r=>setImmediate(r));e.context.OTPandaSession.logout();release(credential());await assert.rejects(p);assert.equal(calls,1);});
test('logout failure marker is advisory only, clears restore hint and offers no access or auto restore',async()=>{const e=env({hash:'#auth=logout-incomplete&state=',hint:true});await e.context.OTPandaSession.ready;assert.equal(e.cleaned,true);assert.equal(e.context.OTPandaSession.status(),'logout-incomplete');assert.equal(e.context.OTPandaSession.access(),undefined);assert.equal(e.context.localStorage.getItem('otpanda-session-present'),undefined);assert.equal(e.context.location.assigned,undefined);assert.equal(e.calls,0);e.context.OTPandaSession.logout();assert.equal(e.context.location.assigned,'https://otpanda-api.abrahammurciano.workers.dev/auth/device/logout');});

test('valid callback automatically prompts once and completes without a second click',async()=>{let prompts=0;const c={token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',challenge:'A'.repeat(43),timeout:120000,userVerification:'required'}},e=env({hash:'#login='+Buffer.from(JSON.stringify(c)).toString('base64url')+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),navigator:{credentials:{get:async()=>{prompts++;return credential();}}},fetchImpl:async()=>({ok:true,text:async()=>JSON.stringify({handoff:token,expiresAt:NOW+60000})})});await e.context.OTPandaSession.ready;for(let i=0;i<12;i++)await Promise.resolve();assert.equal(prompts,1);assert.equal(e.context.OTPandaSession.status(),'completing');assert.ok(e.context.location.assigned.includes('/auth/login/complete#handoff='));});
test('browser gesture denial retains bounded callback for explicit retry without automatic loop',async()=>{let prompts=0;const c={token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',challenge:'A'.repeat(43),timeout:120000,userVerification:'required'}},e=env({hash:'#login='+Buffer.from(JSON.stringify(c)).toString('base64url')+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),navigator:{credentials:{get:async()=>{prompts++;throw new Error('NotAllowedError');}}}});await e.context.OTPandaSession.ready;for(let i=0;i<6;i++)await Promise.resolve();assert.equal(prompts,1);assert.equal(e.context.OTPandaSession.status(),'passkey-ready');assert.equal(e.stored,undefined);e.context.OTPandaSession.clear();await assert.rejects(e.context.OTPandaSession.passkey());assert.equal(prompts,1);});

test('server denial after an assertion never retries the consumed ceremony',async()=>{const e=loginEnv();await e.context.OTPandaSession.ready;e.context.navigator={credentials:{get:async()=>credential()}};e.context.fetch=async()=>({ok:false,text:async()=>'{}'});await e.context.OTPandaSession.passkey(true);assert.equal(e.context.OTPandaSession.status(),'sign-in-required');await assert.rejects(e.context.OTPandaSession.passkey());});
test('automatic OS prompt does not block bootstrap readiness or application mount',async()=>{let finish;const c={token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',challenge:'A'.repeat(43),timeout:120000,userVerification:'required'}},e=env({hash:'#login='+Buffer.from(JSON.stringify(c)).toString('base64url')+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),navigator:{credentials:{get:()=>new Promise(r=>finish=r)}}});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'authenticating');e.context.OTPandaSession.clear();finish(null);await Promise.resolve();assert.equal(e.context.OTPandaSession.status(),'idle');});

test('restoration remembers only bounded navigation enum and clears it on logout',async()=>{
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,view:3})});
 await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.view(),3);
 for(const v of [-1,6,'3',{email:'private'},NaN])assert.throws(()=>e.context.OTPandaSession.setView(v));
 e.context.OTPandaSession.setView(5);assert.equal(e.context.sessionStorage.getItem('otpanda.view.tab.v1'),'5');assert.equal(e.stored,undefined);assert.equal(e.context.OTPandaSession.view(),5);
 await e.context.OTPandaSession.start('restore');const pending=JSON.parse(e.stored);assert.equal(pending.view,5);assert.deepEqual(Object.keys(pending).sort(),['created','restore','state','verifier','view']);
 e.context.OTPandaSession.logout();assert.equal(e.context.OTPandaSession.view(),0);
});
test('bad callback navigation enum never grants access',async()=>{
 for(const view of [-1,6,'security',{query:'secret'}]){
  const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,view})});
  await e.context.OTPandaSession.ready;assert.equal(e.calls,0);assert.equal(e.context.OTPandaSession.access(),undefined);
 }
});

async function renewingEnv(){
 const webcrypto=require('node:crypto').webcrypto;
 let publicKey,clock=NOW,accessIndex=0;
 const issued=['otpda_'+'b'.repeat(54)+'A','otpda_'+'c'.repeat(54)+'A'];
 const data=t=>({access:t,accessExpiresAt:clock+300000,renewal:{lineageId:'lineage_12345',handleId:t.slice(6,18),firstPartyExpiresAt:NOW+30*86400000,serverTime:clock}});
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),fetchImpl:async(url,o)=>{
   if(o.method==='GET')return{ok:true,status:200,text:async()=>'{}'};
   const body=JSON.parse(o.body);assert.equal(o.credentials,'omit');
   if(url.endsWith('/exchange')){publicKey=await webcrypto.subtle.importKey('raw',Buffer.from(body.renewal_key,'base64url'),{name:'ECDSA',namedCurve:'P-256'},false,['verify']);return{ok:true,text:async()=>JSON.stringify(data(issued[0]))};}
   assert.ok(url.endsWith('/renew'));assert.equal(o.headers.Authorization,'Bearer '+issued[accessIndex]);
   const msg=['otpanda-renew-v1','POST /auth/renew',body.lineage_id,issued[accessIndex].slice(6,18),String(body.expires_at)].join('\n');
   assert.equal(await webcrypto.subtle.verify({name:'ECDSA',hash:'SHA-256'},publicKey,Buffer.from(body.signature,'base64url'),new TextEncoder().encode(msg)),true);
   accessIndex++;return{ok:true,text:async()=>JSON.stringify(data(issued[accessIndex]))};
 }});
 e.context.Date={now:()=>clock};await e.context.OTPandaSession.ready;
 return{...e,get stored(){return e.stored;},setClock:n=>clock=n,issued};
}
test('memory-only signing renewal is singleflight, no navigation and no persisted credential',async()=>{
 const e=await renewingEnv();e.setClock(NOW+250000);
 const reads=await Promise.all([e.context.OTPandaSession.read('/v1/manage/entries'),e.context.OTPandaSession.maintain()]);
 assert.equal(e.context.OTPandaSession.access(),e.issued[1]);assert.equal(e.context.location.assigned,undefined);
 assert.equal(e.stored,undefined);assert.equal(e.context.sessionStorage.getItem('otpanda.view.tab.v1'),null);
 assert.ok(!JSON.stringify(e.context).includes('privateKey'));
});
const refuseRenew=e=>{e.context.fetch=async(url)=>url.endsWith('/renew')?{ok:false,status:401,text:async()=>'{}'}:{status:200,text:async()=>'{}'};};
test('unattended tab does not heartbeat; expired access uses cookie restore on user request',async()=>{
 const e=await renewingEnv();e.setClock(NOW+250000);await e.context.OTPandaSession.maintain();assert.equal(e.context.OTPandaSession.access(),e.issued[0]);assert.equal(e.context.location.assigned,undefined);
 e.setClock(NOW+300000);await e.context.OTPandaSession.maintain();assert.equal(e.context.OTPandaSession.status(),'session-paused');assert.equal(e.context.location.assigned,undefined);
 refuseRenew(e);assert.equal((await e.context.OTPandaSession.read('/v1/manage/entries')).status,503);assert.equal(e.context.location.assigned,undefined,'refused resume renewal drops the key first');assert.equal((await e.context.OTPandaSession.read('/v1/manage/entries')).status,503);assert.ok(e.context.location.assigned.includes('/auth/restore?'));assert.equal(e.context.OTPandaSession.status(),'restoring');
});
test('lost renewal response keeps valid reads, never retries handle, restores only after expiry',async()=>{
 const e=await renewingEnv();e.setClock(NOW+250000);let calls=0;e.context.fetch=async(url)=>{if(url.endsWith('/renew')){calls++;throw Error('lost');}return{status:200,text:async()=>'{}'};};
 assert.equal((await e.context.OTPandaSession.read('/v1/manage/entries')).status,200);assert.equal((await e.context.OTPandaSession.read('/v1/manage/entries')).status,200);assert.equal(calls,1);assert.equal(e.context.location.assigned,undefined);
 e.setClock(NOW+300001);await e.context.OTPandaSession.read('/v1/manage/entries');assert.ok(e.context.location.assigned.includes('/auth/restore?'));
});
test('logout during signing cannot submit or resurrect renewal',async()=>{
 const e=await renewingEnv();e.setClock(NOW+250000);let release,calls=0;
 const native=e.context.crypto;e.context.crypto={...native,subtle:{sign:()=>new Promise(r=>release=r)}};
 e.context.fetch=async()=>{calls++;throw Error('must not call');};
 const task=e.context.OTPandaSession.read('/v1/manage/entries');while(!release)await new Promise(r=>setImmediate(r));e.context.OTPandaSession.logout();release(new Uint8Array(64).buffer);await task;assert.equal(calls,0);assert.equal(e.context.OTPandaSession.access(),undefined);assert.equal(e.context.OTPandaSession.status(),'idle');
});
test('server clock anchors access and cookie deadlines without changing lifetime',async()=>{
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),response:{access:token,accessExpiresAt:NOW+3600000+300000,renewal:{lineageId:'lineage_12345',handleId:token.slice(6,18),serverTime:NOW+3600000}}});
 await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'restored');assert.equal(e.context.OTPandaSession.access(),token);assert.equal(e.context.OTPandaSession.accessExpiresAt(),NOW+300000);
});
test('429 renewal cools down without redirect storm or spent-handle retry',async()=>{
 const e=await renewingEnv();e.setClock(NOW+250000);let calls=0;e.context.fetch=async(url)=>{if(url.endsWith('/renew')){calls++;return{ok:false,status:429};}return{status:200,text:async()=>'{}'};};
 await e.context.OTPandaSession.read('/v1/manage/entries');await e.context.OTPandaSession.read('/v1/manage/entries');assert.equal(calls,1);assert.equal(e.context.location.assigned,undefined);
 e.setClock(NOW+300000);await e.context.OTPandaSession.read('/v1/manage/entries');assert.equal(calls,1);assert.equal(e.context.location.assigned,undefined);
 e.setClock(NOW+310001);await e.context.OTPandaSession.read('/v1/manage/entries');assert.equal(calls,2,'resume renewal retried after cooldown');assert.equal(e.context.location.assigned,undefined,'429 never navigates');
});
test('missing cookie deadline cannot activate renewal or bypass first-party restore',async()=>{
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),response:{access:token,accessExpiresAt:NOW+300000,renewal:{lineageId:'lineage_12345',handleId:token.slice(6,18),serverTime:NOW}}});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'restored');e.context.Date={now:()=>NOW+300001};await e.context.OTPandaSession.read('/v1/manage/entries');assert.ok(e.context.location.assigned.includes('/auth/restore?'));
});

test('visible focused view renews without clicks while hidden view sends no heartbeat',async()=>{
 const e=await renewingEnv();e.context.document={visibilityState:'visible',hasFocus:()=>true};e.setClock(NOW+250000);await e.context.OTPandaSession.maintain();assert.equal(e.context.OTPandaSession.access(),e.issued[1]);assert.equal(e.context.location.assigned,undefined);
});
test('malformed successor cannot mutate accepted server clock',async()=>{
 const e=await renewingEnv();e.setClock(NOW+250000);e.context.fetch=async(url)=>url.endsWith('/renew')?{ok:true,text:async()=>JSON.stringify({access:'invalid',accessExpiresAt:1,renewal:{serverTime:NOW+999999999999}})}:{status:200,text:async()=>'{}'};
 await e.context.OTPandaSession.read('/v1/manage/entries');assert.equal(e.context.OTPandaSession.accessExpiresAt(),NOW+300000);assert.equal(e.context.OTPandaSession.access(),e.issued[0]);
});
test('blocked restoration watchdog and bfcache return release stale restore promise',async()=>{
 const e=await renewingEnv();let watchdog;const listeners={};e.context.setTimeout=(f)=>{watchdog=f;};e.context.addEventListener=(name,f)=>{listeners[name]=f;};
 // Reload into a context with lifecycle listeners installed before bootstrap.
 const other=vm.createContext({...e.context,OTPandaSession:undefined,location:{...e.context.location,hash:''},localStorage:{getItem:()=>null,setItem(){},removeItem(){}},sessionStorage:{getItem:()=>null,setItem(){},removeItem(){}}});
 vm.runInContext(script,other);await other.OTPandaSession.ready;assert.equal(typeof listeners.pageshow,'function');listeners.pageshow({persisted:true});assert.equal(other.OTPandaSession.status(),'idle');
 e.setClock(NOW+300001);refuseRenew(e);await e.context.OTPandaSession.read('/v1/manage/entries');await e.context.OTPandaSession.read('/v1/manage/entries');assert.equal(e.context.OTPandaSession.status(),'restoring');assert.equal(typeof watchdog,'function');watchdog();assert.equal(e.context.OTPandaSession.status(),'session-paused');
});
test('429 preserves successful current reads during cooldown',async()=>{
 const e=await renewingEnv();e.setClock(NOW+250000);e.context.fetch=async(url)=>url.endsWith('/renew')?{ok:false,status:429}:{status:200,text:async()=>'{}'};
 assert.equal((await e.context.OTPandaSession.read('/v1/manage/entries')).status,200);assert.equal((await e.context.OTPandaSession.read('/v1/manage/entries')).status,200);
});
test('visible but unfocused window renews, hidden tab does not',async()=>{
 const e=await renewingEnv();e.context.document={visibilityState:'visible',hasFocus:()=>false};e.setClock(NOW+250000);await e.context.OTPandaSession.maintain();assert.equal(e.context.OTPandaSession.access(),e.issued[1]);
});
test('renewal accepts exactly the 5 and 15 minute access windows and rejects other deltas',async()=>{
 for(const [delta,ok] of [[300000,true],[900000,true],[600000,false],[899999,false],[900001,false],[840000,false]]){
  const e=await renewingEnv();const S=NOW+250000;e.setClock(S);
  e.context.fetch=async(url)=>url.endsWith('/renew')?{ok:true,text:async()=>JSON.stringify({access:e.issued[1],accessExpiresAt:S+delta,renewal:{lineageId:'lineage_12345',handleId:e.issued[1].slice(6,18),serverTime:S,firstPartyExpiresAt:NOW+30*86400000}})}:{status:200,text:async()=>'{}'};
  await e.context.OTPandaSession.read('/v1/manage/entries');
  assert.equal(e.context.OTPandaSession.accessExpiresAt(),ok?S+delta:NOW+300000,'delta '+delta);
  assert.equal(e.context.OTPandaSession.access(),ok?e.issued[1]:e.issued[0],'delta '+delta);
 }
});
test('exchange request opts in to the 15 minute access window',async()=>{
 let body;const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),fetchImpl:async(url,o)=>{if(url.endsWith('/auth/exchange'))body=JSON.parse(o.body);return {ok:true,text:async()=>JSON.stringify({access:token,accessExpiresAt:NOW+300000})};}});
 await e.context.OTPandaSession.ready;
 assert.equal(body.access_window,900);assert.deepEqual(Object.keys(body).sort().filter(k=>k!=='renewal_key'),['access_window','code','redirect_uri','verifier']);
});
test('exchange without renewal accepts up to 15 minutes and rejects beyond',async()=>{
 for(const [delta,ok] of [[300000,true],[900000,true],[900001,false]]){
  const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),response:{access:token,accessExpiresAt:NOW+delta}});
  await e.context.OTPandaSession.ready;
  assert.equal(e.context.OTPandaSession.status(),ok?'restored':e.context.OTPandaSession.status(),'delta '+delta);
  assert.equal(e.context.OTPandaSession.access()===token,ok,'delta '+delta);
 }
});
test('successful renewal commits new clock offset only after full validation',async()=>{
 const e=await renewingEnv();e.setClock(NOW+250000);e.context.fetch=async(url)=>url.endsWith('/renew')?{ok:true,text:async()=>JSON.stringify({access:e.issued[1],accessExpiresAt:NOW+950000,renewal:{lineageId:'lineage_12345',handleId:e.issued[1].slice(6,18),serverTime:NOW+650000,firstPartyExpiresAt:NOW+30*86400000}})}:{status:200,text:async()=>'{}'};
 assert.equal((await e.context.OTPandaSession.read('/v1/manage/entries')).status,200);assert.equal(e.context.OTPandaSession.accessExpiresAt(),NOW+550000);
});
test('watchdog releases restore for later retry without replacing PKCE during backoff',async()=>{
 const e=await renewingEnv();e.setClock(NOW+300001);let timer;e.context.setTimeout=(fn)=>timer=fn;refuseRenew(e);
 await e.context.OTPandaSession.read('/v1/manage/entries');await e.context.OTPandaSession.read('/v1/manage/entries');const first=e.stored;timer();await e.context.OTPandaSession.read('/v1/manage/entries');assert.equal(e.stored,first);
 e.setClock(NOW+310002);await e.context.OTPandaSession.read('/v1/manage/entries');assert.notEqual(e.stored,first);
});
test('pageshow persisted releases actual restoring and renewing references',async()=>{
 const listeners={},webcrypto=require('node:crypto').webcrypto;let clock=NOW,release;
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});
 e.context.location.hash='#code='+token+'&state='+state;e.context.sessionStorage.getItem=k=>k==='otpanda.restore.tab.v1'?JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}):null;
 const next='otpda_'+'b'.repeat(54)+'A';e.context.fetch=async()=>({ok:true,text:async()=>JSON.stringify({access:next,accessExpiresAt:clock+300000,renewal:{lineageId:'lineage_12345',handleId:next.slice(6,18),serverTime:clock,firstPartyExpiresAt:NOW+30*86400000}})});
 const other=vm.createContext({...e.context,OTPandaSession:undefined,addEventListener:(n,f)=>listeners[n]=f,Date:{now:()=>clock}});vm.runInContext(script,other);await other.OTPandaSession.ready;
 clock=NOW+300001;await other.OTPandaSession.read('/v1/manage/entries');const first=other.location.assigned;listeners.pageshow({persisted:true});await other.OTPandaSession.read('/v1/manage/entries');assert.notEqual(other.location.assigned,first);
});
test('day-early cookie handoff honors watchdog cooldown and keeps PKCE stable',async()=>{
 let clock=NOW,timer;const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),response:{access:token,accessExpiresAt:NOW+300000,renewal:{lineageId:'lineage_12345',handleId:token.slice(6,18),serverTime:NOW,firstPartyExpiresAt:NOW+43200000}}});e.context.Date={now:()=>clock};await e.context.OTPandaSession.ready;e.context.setTimeout=f=>timer=f;clock=NOW+250000;await e.context.OTPandaSession.read('/v1/manage/entries');const before=e.stored;timer();await e.context.OTPandaSession.read('/v1/manage/entries');assert.equal(e.stored,before);assert.equal(e.context.OTPandaSession.status(),'restored');
});

test('401 cookie restore is singleflight and denied refresh clears hint without loop',async()=>{
 const e=await renewingEnv();e.context.fetch=async()=>({status:401,text:async()=>'{}'});await e.context.OTPandaSession.read('/v1/manage/entries');const nav=e.context.location.assigned;assert.equal((await e.context.OTPandaSession.read('/v1/manage/entries')).status,503);assert.equal(e.context.location.assigned,nav);assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');
 const saved=JSON.parse(e.stored),failed=env({hint:true,hash:'#auth=sign-in&state='+saved.state,saved:e.stored});await failed.context.OTPandaSession.ready;assert.equal(failed.context.OTPandaSession.status(),'sign-in-required');assert.equal(failed.context.localStorage.getItem('otpanda-session-present'),undefined);assert.equal(failed.context.location.assigned,undefined);
});

test('read401 cooldown survives exchange and successful mixed-endpoint reads until logout or elapsed window',async()=>{
 const sessionValues=new Map(),saved=JSON.stringify({state,verifier:'v'.repeat(43),created:NOW});
 const first=env({hash:'#code='+token+'&state='+state,saved,sessionValues});await first.context.OTPandaSession.ready;first.context.fetch=async()=>({status:401,text:async()=>'{}'});await first.context.OTPandaSession.read('/v1/manage/session');assert.ok(first.context.location.assigned.includes('/auth/restore?'));
 const second=env({hash:'#code='+token+'&state='+state,saved,sessionValues});await second.context.OTPandaSession.ready;second.context.fetch=async()=>({status:401,text:async()=>'{}'});assert.equal((await second.context.OTPandaSession.read('/v1/manage/session')).status,503);assert.equal(second.context.location.assigned,undefined);assert.equal(second.context.OTPandaSession.access(),undefined);assert.equal(second.context.localStorage.getItem('otpanda-session-present'),'yes');
 const third=env({hash:'#code='+token+'&state='+state,saved,sessionValues});await third.context.OTPandaSession.ready;third.context.fetch=async()=>({status:200,text:async()=>'{}'});await third.context.OTPandaSession.read('/v1/manage/session');assert.equal(sessionValues.has('otpanda.read.restore.v1'),true);third.context.fetch=async()=>({status:401,text:async()=>'{}'});await third.context.OTPandaSession.read('/v1/manage/session');assert.equal(third.context.location.assigned,undefined);third.context.OTPandaSession.logout();assert.equal(sessionValues.has('otpanda.read.restore.v1'),false);
});

test('401 stalled restore watchdog exposes actionable sign-in instead of dead paused reads',async()=>{
 const e=await renewingEnv();let watchdog;e.context.setTimeout=f=>watchdog=f;e.context.fetch=async()=>({status:401,text:async()=>'{}'});await e.context.OTPandaSession.read('/v1/manage/session');const navigation=e.context.location.assigned;assert.equal(e.context.OTPandaSession.status(),'restoring');watchdog();assert.equal(e.context.OTPandaSession.status(),'sign-in-required');e.setClock(NOW+70000);await e.context.OTPandaSession.maintain();assert.equal(e.context.location.assigned,navigation);assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');
});

test('401 cooldown storage unavailable fails closed and explicit clear resets guard',async()=>{
 const e=await renewingEnv();e.context.sessionStorage.setItem=()=>{throw Error('storage unavailable');};e.context.fetch=async()=>({status:401,text:async()=>'{}'});await e.context.OTPandaSession.read('/v1/manage/session');assert.equal(e.context.location.assigned,undefined);assert.equal(e.context.OTPandaSession.status(),'sign-in-required');assert.equal(e.context.OTPandaSession.access(),undefined);
 const sessionValues=new Map([['otpanda.read.restore.v1',String(NOW)]]),fresh=env({sessionValues});fresh.context.OTPandaSession.clear();assert.equal(sessionValues.has('otpanda.read.restore.v1'),false);
});
test('read401 guard permits another bounded attempt after window without erasing cookie capability',async()=>{
 const sessionValues=new Map([['otpanda.read.restore.v1',String(NOW-60001)]]),e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),sessionValues});await e.context.OTPandaSession.ready;e.context.fetch=async()=>({status:401,text:async()=>'{}'});await e.context.OTPandaSession.read('/v1/manage/session');assert.ok(e.context.location.assigned.includes('/auth/restore?'));assert.equal(sessionValues.get('otpanda.read.restore.v1'),String(NOW));
});

test('page hash is not an auth callback and never consumes a pending ceremony',async()=>{
 const saved=JSON.stringify({state,verifier:'v'.repeat(43),created:NOW});
 const e=env({hash:'#/settings/account-security',saved});await e.context.OTPandaSession.ready;
 assert.equal(e.cleaned,false);assert.equal(e.stored,saved);assert.equal(e.calls,0);
 assert.equal(e.context.OTPandaSession.status(),'idle');assert.equal(e.context.OTPandaNavigation.current(),'settings/account-security');
});
test('page destination survives canonical login and only identifiers are stored',async()=>{
 const e=env({hash:'#/settings/display'});await e.context.OTPandaSession.start('login');
 const record=JSON.parse(e.stored);assert.equal(record.route,'settings/display');
 assert.equal(new URL(e.context.location.assigned).searchParams.get('redirect_uri'),'https://otpanda.github.io/app/');
 assert.ok(!e.context.location.assigned.includes('settings'));
});
test('successful callback restores intended route after proof has been removed',async()=>{
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,route:'settings/account-security'})});
 assert.ok(e.cleaned);await e.context.OTPandaSession.ready;
 assert.equal(e.context.OTPandaNavigation.current(),'settings/account-security');assert.equal(e.context.OTPandaSession.status(),'restored');
});
test('unknown or parameter-bearing page links cannot become commands or destinations',async()=>{
 for(const hash of ['#/settings/devices','#/settings/account-security?signout=all','#/https://evil.test','#/settings/recovery/complete','#/%2e%2e','#/settings/account-security#code=secret']){
  const e=env({hash});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaNavigation.current(),'codes');assert.equal(e.calls,0);assert.equal(e.context.OTPandaSession.status(),'idle');
 }
 const e=env();assert.throws(()=>e.context.OTPandaNavigation.go('https://evil.test'));
});
test('obsolete stored callback route normalizes home without breaking the ceremony',async()=>{
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,route:'settings/organization'})});await e.context.OTPandaSession.ready;assert.equal(e.calls,1);assert.equal(e.context.OTPandaSession.status(),'restored');assert.equal(e.context.OTPandaNavigation.current(),'codes');
});
test('untrusted stored callback route is rejected before exchange',async()=>{
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,route:'https://evil.test'})});await e.context.OTPandaSession.ready;assert.equal(e.calls,0);assert.equal(e.context.OTPandaSession.status(),'sign-in-required');
});
test('page navigation uses history entries and back listeners without action fetches',async()=>{
 const e=env({hash:'#/codes'});const writes=[];
 e.context.history.pushState=(_s,_t,url)=>{writes.push(url);e.context.location.hash=url.slice(url.indexOf('#'));};
 let changed=0;e.context.OTPandaNavigation.listen(()=>changed++);
 e.context.OTPandaNavigation.go('settings/sources');e.context.OTPandaNavigation.go('settings/display');
 assert.deepEqual(writes,['/app/#/settings/sources','/app/#/settings/display']);assert.equal(changed,2);assert.equal(e.calls,0);
});
test('recovery deep links open a view without restoring, sending mail or security effects',async()=>{
 for(const hash of ['#/recovery','#/recovery/start','#/recovery/finish']){
  const e=env({hash,hint:true});await e.context.OTPandaSession.ready;
  assert.equal(e.context.location.assigned,undefined);assert.equal(e.calls,0);assert.equal(e.context.OTPandaSession.status(),'idle');
 }
});
test('real history events select page and sanitize unknown destinations without fetching',async()=>{
 const e=env({hash:'#/codes'}),handlers={};
 e.context.addEventListener=(name,f)=>{handlers[name]=f;};
 e.context.history.pushState=(_s,_t,url)=>{e.context.location.hash=url.slice(url.indexOf('#'));};
 e.context.history.replaceState=(_s,_t,url)=>{e.context.location.hash=url.slice(url.indexOf('#'));};
 const c=vm.createContext({...e.context,OTPandaSession:undefined,OTPandaNavigation:undefined});vm.runInContext(script,c);await c.OTPandaSession.ready;
 c.location.hash='#/settings/account-security';handlers.popstate();assert.equal(c.OTPandaNavigation.current(),'settings/account-security');
 c.location.hash='#/settings/account-security';handlers.hashchange();assert.equal(c.OTPandaNavigation.current(),'settings/account-security');
 c.location.hash='#/settings/account-security?revoke=true';handlers.hashchange();assert.equal(c.OTPandaNavigation.current(),'codes');assert.equal(c.location.hash,'#/codes');assert.equal(e.calls,0);
});
test('public route exit restores existing cookie hint and public routes are not persisted',async()=>{
 const values=new Map([['otpanda.route.tab.v1','recovery/finish']]);
 const cold=env({sessionValues:values});await cold.context.OTPandaSession.ready;assert.equal(cold.context.OTPandaNavigation.current(),'codes');
 const e=env({hash:'#/recovery',hint:true});e.context.history.pushState=()=>{};await e.context.OTPandaSession.ready;e.context.OTPandaNavigation.go('codes');for(let n=0;n<50&&!e.context.location.assigned;n++)await new Promise(r=>setTimeout(r,2));assert.ok(e.context.location.assigned.includes('/auth/restore?'));
});

test('hung management read and body abort and permit the next read automatically',async()=>{for(const bodyHung of [false,true]){const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;let timer,aborted;e.context.setTimeout=f=>(timer=f,1);e.context.clearTimeout=()=>{};e.context.fetch=async(u,o)=>{aborted=o.signal;return bodyHung?{status:200,body:{getReader:()=>({read:()=>new Promise(()=>{}),cancel(){},releaseLock(){}})}}:await new Promise(()=>{});};const pending=e.context.OTPandaSession.read('/v1/manage/entries');await new Promise(r=>setImmediate(r));timer();await assert.rejects(pending);assert.equal(aborted.aborted,true);e.context.fetch=async()=>({status:200,text:async()=>'{}'});assert.equal((await e.context.OTPandaSession.read('/v1/manage/entries')).status,200);}});

test('hung signed renewal is bounded and valid access remains usable',async()=>{
 const e=await renewingEnv();e.setClock(NOW+250000);const timers=[];let signal;
 e.context.setTimeout=f=>(timers.push(f),timers.length);e.context.clearTimeout=()=>{};
 e.context.fetch=async(u,o)=>{signal=o.signal;return await new Promise(()=>{});};
 const pending=e.context.OTPandaSession.read('/v1/manage/entries');
 // Crypto signing is asynchronous. Wait for the deadline to be installed,
 // rather than assuming the runner can finish the signature in 20ms.
 const nextDeadline=async()=>{const until=Date.now()+5000;while(!timers.length&&Date.now()<until)await new Promise(r=>setTimeout(r,2));assert.ok(timers.length,'request installed its deadline');return timers.shift();};
 (await nextDeadline())();
 (await nextDeadline())();
 await assert.rejects(pending);assert.equal(signal.aborted,true);assert.equal(e.context.OTPandaSession.status(),'restored');
});

test('TOTP enrollment is one direct request: no passkey step, no cookies or persisted key',async()=>{
 const e=await addKeyEnv(),steps=[],key='GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ';let prompts=0;
 e.context.navigator={credentials:{get:async()=>{prompts++;return credential();}}};
 e.context.fetch=async(url,o)=>{steps.push(url);assert.equal(o.credentials,'omit');assert.equal(o.redirect,'error');assert.equal(o.cache,'no-store');assert.equal(o.headers.Authorization,'Bearer '+token);const b=JSON.parse(o.body);assert.equal(b.secret,key);assert.equal(b.label,'Example');assert.equal(b.account,'person');assert.deepEqual(Object.keys(b).sort(),['account','label','secret']);return{ok:true,text:async()=>' {"entryId":"new-entry"}'};};
 assert.equal(await e.context.OTPandaSession.addTotp('Example','person',key),'new-entry');assert.equal(prompts,0);assert.equal(steps.length,1);assert.ok(steps[0].endsWith('/v1/manage/totp'));assert.equal(e.stored,undefined);assert.equal([...e.context.localStorage.getItem('otpanda-session-present')].join(''),'yes');
});
test('TOTP enrollment sends catalogId only when chosen, and rejects bad ids before any request',async()=>{
 const e=await addKeyEnv(),keys=[],key='GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ';let prompts=0;
 e.context.navigator={credentials:{get:async()=>{prompts++;return credential();}}};
 e.context.fetch=async(url,o)=>{const b=JSON.parse(o.body);keys.push(Object.keys(b).sort().join());return{ok:true,text:async()=>' {"entryId":"new-entry"}'};};
 for(const bad of ['','Git Hub','a/b','-x','x'.repeat(129),5,null])await assert.rejects(e.context.OTPandaSession.addTotp('Example','person',key,bad));
 assert.equal(prompts,0);assert.equal(keys.length,0);
 assert.equal(await e.context.OTPandaSession.addTotp('Example','person',key,'github.com'),'new-entry');
 assert.deepEqual(keys,['account,catalogId,label,secret']);assert.equal(prompts,0);
});

test('TOTP logout while the add request is in flight cannot report success',async()=>{const e=await addKeyEnv();let release,calls=0;e.context.fetch=()=>{calls++;return new Promise(r=>release=r);};const p=e.context.OTPandaSession.addTotp('Example','','GEZDGNBVGY3TQOJQ');while(!release)await new Promise(r=>setImmediate(r));e.context.OTPandaSession.logout();release({ok:true,text:async()=>' {"entryId":"new-entry"}'});await assert.rejects(p);assert.equal(calls,1);});
test('TOTP code lookup is bounded no-store GET and late logout hides response',async()=>{const e=await addKeyEnv();let release;e.context.fetch=(url,o)=>{assert.equal(url,'https://otpanda-api.abrahammurciano.workers.dev/v1/manage/totp-code?entry=new-entry');assert.equal(o.method,'GET');assert.equal(o.credentials,'omit');assert.equal(o.cache,'no-store');return new Promise(r=>release=()=>r({status:200,text:async()=>'{"code":"123456"}'}));};const p=e.context.OTPandaSession.totpCode('new-entry');while(!release)await new Promise(r=>setImmediate(r));e.context.OTPandaSession.logout();release();assert.deepEqual(JSON.parse(JSON.stringify(await p)),{status:401,body:'{}'});});

// Resume after the access life: bearer-less signed request, no navigation.
test('lapsed tab with its key sends a bearer-less signed resume (new domain, head handle id) and never navigates; cookie under 24h no longer forces a redirect',async()=>{
 const e=await renewingEnv();e.context.document={visibilityState:'visible'};e.setClock(NOW+3600000);
 let seen;e.context.fetch=async(url,o)=>{seen={url,o};return{ok:true,text:async()=>JSON.stringify({access:e.issued[1],accessExpiresAt:NOW+3600000+300000,renewal:{lineageId:'lineage_12345',handleId:e.issued[1].slice(6,18),serverTime:NOW+3600000,firstPartyExpiresAt:NOW+30*86400000}})};};
 assert.equal(await e.context.OTPandaSession.maintain(),true);
 assert.ok(seen.url.endsWith('/auth/renew'));assert.equal(seen.o.headers.Authorization,undefined);assert.equal(seen.o.credentials,'omit');
 const b=JSON.parse(seen.o.body);assert.deepEqual(Object.keys(b).sort(),['access_window','expires_at','handle_id','lineage_id','signature']);assert.equal(b.access_window,900);assert.equal(b.handle_id,e.issued[0].slice(6,18));
 assert.equal(e.context.location.assigned,undefined);assert.equal(e.context.OTPandaSession.access(),e.issued[1]);
});
test('hidden lapsed tab sends nothing until shown; a 429 or an offline error on resume never navigates and keeps the key',async()=>{
 const e=await renewingEnv();e.context.document={visibilityState:'hidden'};e.setClock(NOW+3600000);let calls=0;e.context.fetch=async()=>{calls++;throw new TypeError('offline');};
 assert.equal(await e.context.OTPandaSession.maintain(),false);assert.equal(calls,0);
 e.context.document.visibilityState='visible';await e.context.OTPandaSession.maintain();assert.equal(calls,1);assert.equal(e.context.location.assigned,undefined);
 e.setClock(NOW+3600000+10001);e.context.fetch=async()=>({ok:false,status:429,text:async()=>'{}'});await e.context.OTPandaSession.maintain();assert.equal(e.context.location.assigned,undefined);
});
test('cookie deadline already passed: lapsed tab with its key still resumes in place, never navigates solely for the cookie',async()=>{
 const e=await renewingEnv();e.context.document={visibilityState:'visible'};const T=NOW+31*86400000;e.setClock(T);let calls=0;
 e.context.fetch=async()=>{calls++;return{ok:true,text:async()=>JSON.stringify({access:e.issued[1],accessExpiresAt:T+300000,renewal:{lineageId:'lineage_12345',handleId:e.issued[1].slice(6,18),serverTime:T,firstPartyExpiresAt:NOW+30*86400000}})};};
 assert.equal(await e.context.OTPandaSession.maintain(),true);assert.equal(calls,1);assert.equal(e.context.location.assigned,undefined);assert.equal(e.context.OTPandaSession.access(),e.issued[1]);
});

test('Gmail status unavailable is honest and never starts OAuth',async()=>{const e=await addKeyEnv();let calls=0;e.context.fetch=async(url,o)=>{calls++;assert.ok(url.endsWith('/v1/manage/gmail-source/status'));assert.equal(o.credentials,'omit');assert.equal(o.cache,'no-store');return{status:503,text:async()=>'{}'};};const r=await e.context.OTPandaSession.gmailSourceStatus();assert.equal(r.status,200);assert.equal(JSON.parse(r.body).ready,false);assert.equal(calls,1);assert.equal(e.context.location.assigned,undefined);});
const GS='https://www.googleapis.com/auth/';const gmailAuthUrl=(o={})=> 'https://accounts.google.com/o/oauth2/v2/auth?'+new URLSearchParams({client_id:'367143149550-cu61adcdqclntipnl84e096kp35vduvk.apps.googleusercontent.com',redirect_uri:'https://otpanda-api.abrahammurciano.workers.dev/sources/gmail/oauth/callback',response_type:'code',scope:[GS+'gmail.readonly',GS+'gmail.labels',GS+'gmail.settings.basic'].join(' '),access_type:'offline',prompt:'consent',include_granted_scopes:'false',state:'a'.repeat(64),code_challenge:'A'.repeat(43),code_challenge_method:'S256',...o});
test('Gmail source needs passkey then validates separate label-mode OAuth destination',async()=>{const e=await addKeyEnv();let prompts=0,posts=0;e.context.navigator={credentials:{get:async()=>{prompts++;return credential();}}};e.context.fetch=async(url,o)=>{posts++;assert.equal(o.credentials,'omit');assert.equal(o.headers.Authorization,'Bearer '+token);const v=JSON.parse(o.body);assert.equal(v.action,'connect');assert.equal(v.sourceId,'');return{ok:true,text:async()=>JSON.stringify(url.endsWith('/begin')?{token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',userVerification:'required',challenge:'A'.repeat(43),allowCredentials:[]}}:{ok:true,authorizationUrl:gmailAuthUrl()})};};await e.context.OTPandaSession.connectGmail();assert.equal(prompts,1);assert.equal(posts,2);assert.equal(new URL(e.context.location.assigned).origin,'https://accounts.google.com');assert.equal(e.stored,undefined);});
test('Gmail source rejects unapproved OAuth scopes or endpoint',async()=>{for(const replacement of ['https://evil.test/','https://accounts.google.com/o/oauth2/v2/auth?scope=mail.google.com']){const e=await addKeyEnv();e.context.navigator={credentials:{get:async()=>credential()}};e.context.fetch=async url=>({ok:true,text:async()=>JSON.stringify(url.endsWith('/begin')?{token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',userVerification:'required',challenge:'A'.repeat(43),allowCredentials:[]}}:{ok:true,authorizationUrl:replacement})});await assert.rejects(e.context.OTPandaSession.connectGmail());assert.equal(e.context.location.assigned,undefined);}});
test('Gmail logout during passkey prompt cannot submit connect or navigate',async()=>{const e=await addKeyEnv();let release,posts=0;e.context.navigator={credentials:{get:()=>new Promise(r=>release=r)}};e.context.fetch=async()=>{posts++;return{ok:true,text:async()=>JSON.stringify({token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',userVerification:'required',challenge:'A'.repeat(43),allowCredentials:[]}})};};const p=e.context.OTPandaSession.connectGmail();while(!release)await new Promise(r=>setImmediate(r));e.context.OTPandaSession.clear();release(credential());await assert.rejects(p);assert.equal(posts,1);assert.equal(e.context.location.assigned,undefined);});

test('Gmail OAuth must request exactly the three disclosed scopes at the current callback',async()=>{for(const o of [{scope:GS+'gmail.readonly'},{scope:GS+'gmail.readonly '+GS+'gmail.labels'},{scope:[GS+'gmail.readonly',GS+'gmail.labels',GS+'gmail.settings.basic',GS+'gmail.modify'].join(' ')},{scope:[GS+'gmail.readonly',GS+'gmail.readonly',GS+'gmail.labels'].join(' ')},{redirect_uri:'https://otpanda-api.abrahammurciano.workers.dev/sources/gmail/callback'}]){const e=await addKeyEnv();e.context.navigator={credentials:{get:async()=>credential()}};e.context.fetch=async url=>({ok:true,text:async()=>JSON.stringify(url.endsWith('/begin')?{token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',userVerification:'required',challenge:'A'.repeat(43),allowCredentials:[]}}:{ok:true,authorizationUrl:gmailAuthUrl(o)})});await assert.rejects(e.context.OTPandaSession.connectGmail());assert.equal(e.context.location.assigned,undefined);}});
test('Gmail OAuth scope order does not matter',async()=>{const e=await addKeyEnv();e.context.navigator={credentials:{get:async()=>credential()}};e.context.fetch=async url=>({ok:true,text:async()=>JSON.stringify(url.endsWith('/begin')?{token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',userVerification:'required',challenge:'A'.repeat(43),allowCredentials:[]}}:{ok:true,authorizationUrl:gmailAuthUrl({scope:[GS+'gmail.settings.basic',GS+'gmail.readonly',GS+'gmail.labels'].join(' ')})})});await e.context.OTPandaSession.connectGmail();assert.ok(e.context.location.assigned);});
function disconnectEnv(finalBody,finalOk=true){return addKeyEnv().then(e=>{e.context.navigator={credentials:{get:async()=>credential()}};e.context.fetch=async url=>({ok:url.endsWith('/begin')||finalOk,text:async()=>JSON.stringify(url.endsWith('/begin')?{token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',userVerification:'required',challenge:'A'.repeat(43),allowCredentials:[]}}:finalBody)});return e;});}
test('Gmail disconnect returns only sanitized booleans from the API result',async()=>{const e=await disconnectEnv({disconnected:true,remoteRevoked:false,googlePermissionRemains:true,artifactsRemoved:true,leaked:'x'});const r=JSON.parse(await e.context.OTPandaSession.disconnectGmail('source_1'));assert.deepEqual(r,{disconnected:true,googlePermissionRemains:true,lifecycleBlocked:false,artifactsRemoved:true});});
test('Gmail disconnect reports unresolved lifecycle without claiming artifact removal',async()=>{const e=await disconnectEnv({disconnected:true,remoteRevoked:false,googlePermissionRemains:true,lifecycleBlocked:true});const r=JSON.parse(await e.context.OTPandaSession.disconnectGmail('source_1'));assert.deepEqual(r,{disconnected:true,googlePermissionRemains:true,lifecycleBlocked:true});});
test('Gmail disconnect blocked by an in-flight operation changes nothing and is reported, not thrown',async()=>{const e=await disconnectEnv({disconnected:false,lifecycleBlocked:true});const r=JSON.parse(await e.context.OTPandaSession.disconnectGmail('source_1'));assert.equal(r.disconnected,false);assert.equal(r.lifecycleBlocked,true);});
test('Gmail disconnect plain failure still throws',async()=>{const e=await disconnectEnv({disconnected:false});await assert.rejects(e.context.OTPandaSession.disconnectGmail('source_1'));});

// Signed-in "Connect Google": same tab, marker holds only state and route.
const LINK_KEY='otpanda.google-link.tab.v1',ticketValue='t'.repeat(43),pendingLink=(extra={})=>({email:'a@example.test',kind:'link-only',token,expiresAt:NOW+600000,...extra});
const linkHash=(g,st=state)=>'#google='+encodeURIComponent(JSON.stringify(g))+'&state='+st;
const marker=(patch={})=>JSON.stringify({state,route:'settings/account-security',created:NOW,...patch});
function linkEnv(hash,m=marker()){const sessionValues=new Map(m?[[LINK_KEY,m]]:[]);const e=env({hint:true,hash,sessionValues});return {e,sessionValues};}
const restoreNotice=e=>JSON.parse(e.stored).linkNotice;
test('connectGoogle asks for a ticket with the memory bearer, stores only state and route, keeps session and hint',async()=>{
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;
 assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');
 let call;e.context.fetch=async(url,o)=>{call={url,o};return{ok:true,status:200,text:async()=>JSON.stringify({ticket:ticketValue,expiresAt:NOW+60000})};};
 const sv=new Map();e.context.sessionStorage.setItem=(k,v)=>sv.set(k,v);
 assert.equal(await e.context.OTPandaSession.connectGoogle(),'');
 assert.match(call.url,/\/v1\/manage\/google\/link\/ticket$/);assert.equal(call.o.method,'POST');assert.equal(call.o.headers.Authorization,'Bearer '+token);assert.equal(call.o.credentials,'omit');
 const sent=JSON.parse(call.o.body);assert.deepEqual(Object.keys(sent),['state']);assert.match(sent.state,/^[A-Za-z0-9_-]{43}$/);
 const m=JSON.parse(sv.get(LINK_KEY));assert.equal(m.state,sent.state);assert.deepEqual(Object.keys(m).sort(),['created','route','state']);assert.ok(!sv.get(LINK_KEY).includes(token));
 assert.match(e.context.location.assigned,/\/auth\/google\/link\/start\?ticket=t{43}$/);
 assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');assert.equal(e.context.OTPandaSession.access(),token);
});
test('connectGoogle refusals return a reason and never navigate or store a marker',async()=>{
 for(const [status,body,reason] of [[409,{error:'no_passkey'},'no_passkey'],[409,{error:'already_linked'},'already_linked'],[429,{error:'retry'},'retry'],[401,{},'signin'],[500,{},'unavailable']]){
  const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;
  e.context.fetch=async()=>({ok:false,status,text:async()=>JSON.stringify(body)});const sv=new Map();e.context.sessionStorage.setItem=(k,v)=>sv.set(k,v);
  assert.equal(await e.context.OTPandaSession.connectGoogle(),reason);assert.equal(e.context.location.assigned,undefined);assert.equal(sv.size,0);assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');
 }
});
test('link-only return with matching marker shows verify, keeps hint, no access, marker consumed',async()=>{
 const {e,sessionValues}=linkEnv(linkHash(pendingLink()));assert.ok(e.cleaned);await e.context.OTPandaSession.ready;
 assert.equal(e.context.OTPandaSession.status(),'google-link-only');assert.equal(e.context.OTPandaSession.email(),'a@example.test');assert.equal(e.context.OTPandaSession.access(),undefined);
 assert.equal(sessionValues.has(LINK_KEY),false);assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');assert.equal(e.context.location.assigned,undefined);assert.equal(e.calls,0);
});
test('link-only passkey verify uses continuation header only, then restores with a connected notice and never calls complete',async()=>{
 const {e}=linkEnv(linkHash(pendingLink()));await e.context.OTPandaSession.ready;const calls=[];
 e.context.navigator={credentials:{get:async()=>credential()}};
 e.context.fetch=async(url,o)=>{calls.push({url,o});assert.equal(o.headers['X-OTPanda-Continuation'],token);assert.equal(o.headers.Authorization,undefined);assert.equal(o.credentials,'omit');return{ok:true,status:200,text:async()=>JSON.stringify(url.endsWith('/begin')?{token,options:{rpId:'otpanda.github.io',challenge:'A'.repeat(43),userVerification:'required',timeout:120000,allowCredentials:[]}}:{status:'ok'})};};
 await e.context.OTPandaSession.googleContinue('link-only');
 assert.deepEqual(calls.map(c=>c.url.split('/').pop()),['begin','verify']);const v=JSON.parse(calls[1].o.body);assert.deepEqual(Object.keys(v).sort(),['ceremony','emailProof','response']);assert.equal(v.emailProof,'');
 assert.match(e.context.location.assigned,/\/auth\/restore\?/);assert.ok(!e.context.location.assigned.includes('/continue/complete'));
 assert.equal(restoreNotice(e),'connected');assert.equal(JSON.parse(e.stored).route,'settings/account-security');assert.ok(!e.stored.includes(token));
 assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');
});
test('dismissed passkey prompt keeps the pending link; cancel restores with a cancelled notice',async()=>{
 const {e}=linkEnv(linkHash(pendingLink()));await e.context.OTPandaSession.ready;
 e.context.navigator={credentials:{get:async()=>{throw Error('NotAllowed');}}};
 e.context.fetch=async()=>({ok:true,status:200,text:async()=>JSON.stringify({token,options:{rpId:'otpanda.github.io',challenge:'A'.repeat(43),userVerification:'required',timeout:120000,allowCredentials:[]}})});
 await assert.rejects(()=>e.context.OTPandaSession.googleContinue('link-only'));assert.equal(e.context.location.assigned,undefined);assert.equal(e.context.OTPandaSession.status(),'google-link-only');
 await e.context.OTPandaSession.googleContinue('link-cancel');assert.match(e.context.location.assigned,/\/auth\/restore\?/);assert.equal(restoreNotice(e),'cancelled');
});
test('refused begin or verify restores with a restart notice, session hint kept',async()=>{
 for(const failAt of ['begin','verify']){
  const {e}=linkEnv(linkHash(pendingLink()));await e.context.OTPandaSession.ready;
  e.context.navigator={credentials:{get:async()=>credential()}};
  e.context.fetch=async url=>url.endsWith('/'+failAt)?{ok:false,status:403,text:async()=>'{"error":"restart"}'}:{ok:true,status:200,text:async()=>JSON.stringify({token,options:{rpId:'otpanda.github.io',challenge:'A'.repeat(43),userVerification:'required',timeout:120000,allowCredentials:[]}})};
  await e.context.OTPandaSession.googleContinue('link-only');assert.match(e.context.location.assigned,/\/auth\/restore\?/);assert.equal(restoreNotice(e),'restart');assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');
 }
});
test('an ordinary Google continuation with a live link marker stays ordinary and keeps the marker',async()=>{
 const sessionValues=new Map([[LINK_KEY,marker({state:'m'.repeat(43)})]]);const g={email:'a@example.test',kind:'link',token,expiresAt:NOW+600000};
 const e=env({hash:linkHash(g),saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),sessionValues});await e.context.OTPandaSession.ready;
 assert.equal(e.context.OTPandaSession.status(),'google-link');assert.equal(sessionValues.has(LINK_KEY),true);
});
test('restore carrying a link notice exposes it exactly once; bad notices are refused',async()=>{
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,route:'settings/account-security',linkNotice:'connected'})});await e.context.OTPandaSession.ready;
 assert.equal(e.context.OTPandaSession.status(),'restored');assert.equal(e.context.OTPandaSession.googleLinkResult(),'connected');assert.equal(e.context.OTPandaSession.googleLinkResult(),'');
 const bad=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,linkNotice:'<b>'})});await bad.context.OTPandaSession.ready;
 assert.equal(bad.context.OTPandaSession.status(),'sign-in-required');assert.equal(bad.context.OTPandaSession.googleLinkResult(),'');
});
const restores=e=>/\/auth\/restore\?/.test(e.context.location.assigned??'');
const OLD=NOW-600001,ANCIENT=NOW-90000000;
test('link-only success needs the exact state and a marker under 10 minutes; without a matching marker it is an unknown hash',async()=>{
 for(const [hash,m] of [[linkHash(pendingLink()),null],[linkHash(pendingLink(),'x'.repeat(43)),marker()],[linkHash(pendingLink(),'x'.repeat(43)),marker({created:OLD})]]){
  const {e}=linkEnv(hash,m);await e.context.OTPandaSession.ready;assert.notEqual(e.context.OTPandaSession.status(),'google-link-only');assert.equal(e.context.OTPandaSession.access(),undefined);assert.equal(e.context.location.assigned,undefined);assert.equal(e.context.OTPandaSession.status(),'sign-in-required');assert.equal(e.context.localStorage.getItem('otpanda-session-present'),undefined);
 }
});
test('a matching-state link return that is malformed ends the attempt: restore only, hint kept, never the sign-in parser',async()=>{
 for(const hash of [linkHash(pendingLink({extra:1})),linkHash(pendingLink({kind:'link'})),linkHash(pendingLink({kind:'email'})),linkHash(pendingLink({token:'bad'})),linkHash(pendingLink({expiresAt:NOW-1})),linkHash(pendingLink({expiresAt:NOW+700000})),linkHash(pendingLink({email:5})),'#google=%7Bnot-json&state='+state,'#link=bogus&state='+state]){
  const {e,sessionValues}=linkEnv(hash);await e.context.OTPandaSession.ready;
  assert.notEqual(e.context.OTPandaSession.status(),'google-link-only');assert.ok(restores(e),hash);assert.equal(restoreNotice(e),'restart');assert.equal(sessionValues.has(LINK_KEY),false);assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');assert.equal(e.context.OTPandaSession.access(),undefined);assert.ok(!e.stored.includes(token));
 }
});
test('a matching but older-than-10-minutes link-only return restores only, never offers or accepts the token',async()=>{
 for(const created of [OLD,ANCIENT]){
  const {e,sessionValues}=linkEnv(linkHash(pendingLink()),marker({created}));await e.context.OTPandaSession.ready;
  assert.notEqual(e.context.OTPandaSession.status(),'google-link-only');assert.ok(restores(e));assert.equal(restoreNotice(e),'restart');assert.equal(sessionValues.has(LINK_KEY),false);assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');assert.ok(!e.stored.includes(token));
 }
});
test('link restart or mismatch ends the attempt at any marker age: restore, notice, hint kept; wrong state with a live marker restores only; no marker is ordinary',async()=>{
 for(const created of [NOW,OLD,ANCIENT])for(const [reason,st] of [['restart',state],['restart',''],['mismatch',state],['restart','x'.repeat(43)],['mismatch','y'.repeat(43)],['bogus','x'.repeat(43)]]){
  const {e,sessionValues}=linkEnv('#link='+reason+'&state='+st,marker({created}));await e.context.OTPandaSession.ready;
  assert.ok(restores(e));assert.equal(restoreNotice(e),['restart','mismatch'].includes(reason)?reason:'restart');assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');assert.equal(sessionValues.has(LINK_KEY),false);
 }
 for(const [m,st] of [[null,state],[null,'x'.repeat(43)]]){
  const {e}=linkEnv('#link=restart&state='+st,m);await e.context.OTPandaSession.ready;assert.equal(e.context.location.assigned,undefined);assert.equal(e.context.OTPandaSession.status(),'sign-in-required');
 }
});
test('ordinary failure hash with a link marker and no saved ordinary record only restores; with a saved record or no marker it stays ordinary',async()=>{
 for(const created of [NOW,OLD,ANCIENT])for(const hash of ['#auth=restart&state=','#auth=retry&state=','#auth=restart&state='+state]){
  const {e,sessionValues}=linkEnv(hash,marker({created}));await e.context.OTPandaSession.ready;
  assert.ok(restores(e));assert.equal(restoreNotice(e),'restart');assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');assert.equal(sessionValues.has(LINK_KEY),false);
 }
 const savedRecord=JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,restoreRetried:true});
 const withKey=env({hint:true,hash:'#auth=restart&state='+state,saved:savedRecord,sessionValues:new Map([[LINK_KEY,marker()]])});await withKey.context.OTPandaSession.ready;
 assert.equal(withKey.context.localStorage.getItem('otpanda-session-present'),'yes');assert.equal(withKey.context.location.assigned,undefined);
 const noMarker=linkEnv('#auth=restart&state=',null);await noMarker.e.context.OTPandaSession.ready;assert.equal(noMarker.e.context.localStorage.getItem('otpanda-session-present'),undefined);assert.equal(noMarker.e.context.location.assigned,undefined);
 for(const hash of ['#auth=sign-in&state=','#auth=restart&state=&x=1','#auth=email-sent&state=']){
  const {e}=linkEnv(hash);await e.context.OTPandaSession.ready;assert.equal(e.context.location.assigned,undefined);
 }
});


const SID_A='a'.repeat(64),SID_B='b'.repeat(64);
async function restoredEnv(){const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'restored');return e;}
const PIC='https://lh3.googleusercontent.com/a/x=s96-c';
test('profile cache: read hit needs the same owner and sign-in session',async()=>{const e=await restoredEnv(),s=e.context.OTPandaSession;s.profileWrite('o1',SID_A,'a@example.test',PIC);const hit=JSON.parse(s.profileRead('o1',SID_A));assert.equal(hit.email,'a@example.test');assert.equal(hit.picture,PIC);assert.equal(Object.keys(hit).sort().join(','),'email,picture,savedAt');assert.equal(s.profileRead('o2',SID_A),'');assert.equal(e.context.localStorage.getItem('otpanda-profile-v1'),undefined);s.profileWrite('o1',SID_A,'a@example.test');assert.equal(s.profileRead('o1',SID_B),'');assert.equal(e.context.localStorage.getItem('otpanda-profile-v1'),undefined);assert.equal(s.profileRead('o1','not-hex'),'');});
test('profile cache: the display name round-trips and unsafe names are dropped',async()=>{const e=await restoredEnv(),s=e.context.OTPandaSession;s.profileWrite('o1',SID_A,'a@example.test',PIC,'Abe M');const hit=JSON.parse(s.profileRead('o1',SID_A));assert.equal(hit.name,'Abe M');assert.equal(Object.keys(hit).sort().join(','),'email,name,picture,savedAt');s.profileWrite('o1',SID_A,'a@example.test',null,'bad\u202ename');const raw=e.context.localStorage.getItem('otpanda-profile-v1');assert.equal(Object.keys(JSON.parse(raw)).sort().join(','),'email,ownerId,savedAt,sessionId','an invalid name is not stored');assert.equal(JSON.parse(s.profileRead('o1',SID_A)).name,undefined);});
test('profile cache: stores no tokens and drops non-Google pictures',async()=>{const e=await restoredEnv(),s=e.context.OTPandaSession;s.profileWrite('o1',SID_A,'a@example.test','https://evil.test/x.png');const raw=e.context.localStorage.getItem('otpanda-profile-v1');assert.equal(Object.keys(JSON.parse(raw)).sort().join(','),'email,ownerId,savedAt,sessionId');assert.equal(raw.includes(token),false);s.profileWrite('o1','bad','x@example.test');assert.equal(JSON.parse(e.context.localStorage.getItem('otpanda-profile-v1')).email,'a@example.test');});
test('profile cache: malformed record is wiped on read',async()=>{const e=await restoredEnv(),s=e.context.OTPandaSession;e.context.localStorage.setItem('otpanda-profile-v1','{"ownerId":"o1","sessionId":"'+SID_A+'","email":"a@example.test","savedAt":1,"extra":1}');assert.equal(s.profileRead('o1',SID_A),'');assert.equal(e.context.localStorage.getItem('otpanda-profile-v1'),undefined);e.context.localStorage.setItem('otpanda-profile-v1','nope');assert.equal(s.profileRead('o1',SID_A),'');assert.equal(e.context.localStorage.getItem('otpanda-profile-v1'),undefined);});
test('profile cache: logout wipes it and a late write after logout stores nothing',async()=>{const e=await restoredEnv(),s=e.context.OTPandaSession;s.profileWrite('o1',SID_A,'a@example.test');assert.ok(e.context.localStorage.getItem('otpanda-profile-v1'));s.logout();assert.equal(e.context.localStorage.getItem('otpanda-profile-v1'),undefined);s.profileWrite('o1',SID_A,'a@example.test');assert.equal(e.context.localStorage.getItem('otpanda-profile-v1'),undefined);assert.equal(s.profileRead('o1',SID_A),'');});
test('profile cache: write is refused when not restored',async()=>{const e=env({});await e.context.OTPandaSession.ready;e.context.OTPandaSession.profileWrite('o1',SID_A,'a@example.test');assert.equal(e.context.localStorage.getItem('otpanda-profile-v1'),undefined);});
test('profile cache: failed (sign-in) restore wipes a leftover cache',async()=>{const e=env({hint:true});e.context.localStorage.setItem('otpanda-profile-v1','{}');await e.context.OTPandaSession.ready;const saved=JSON.parse(e.stored),failed=env({hint:true,hash:'#auth=sign-in&state='+saved.state,saved:e.stored});failed.context.localStorage.setItem('otpanda-profile-v1','{}');await failed.context.OTPandaSession.ready;assert.equal(failed.context.localStorage.getItem('otpanda-profile-v1'),undefined);});
test('profile cache: a fresh sign-in wipes the previous account cache',async()=>{const e=env({hint:true});e.context.localStorage.setItem('otpanda-profile-v1','{"old":1}');await e.context.OTPandaSession.ready;await e.context.OTPandaSession.start('google');assert.equal(e.context.localStorage.getItem('otpanda-profile-v1'),undefined);});
test('profile cache: restore start keeps the cache',async()=>{const e=env({hint:true});e.context.localStorage.setItem('otpanda-profile-v1','{"old":1}');await e.context.OTPandaSession.ready;assert.equal(e.context.localStorage.getItem('otpanda-profile-v1'),'{"old":1}');});
test('profile cache: only the exact cache-v1 session view is readable, no query passthrough',async()=>{const e=await restoredEnv(),s=e.context.OTPandaSession;e.context.fetch=async url=>({ok:true,status:200,text:async()=>JSON.stringify({url})});const r=await s.read('/v1/manage/session?view=cache-v1');assert.equal(r.status,200);assert.match(JSON.parse(r.body).url,/\/v1\/manage\/session\?view=cache-v1$/);for(const p of ['/v1/manage/session?view=x','/v1/manage/session?view=cache-v1&a=1','/v1/manage/entries?view=cache-v1'])await assert.rejects(()=>s.read(p),/Read path required/);});

test('only a server sign-in answer removes the session hint, transient and non-ending values keep it',async()=>{for(const [value,ends] of [['restart',false],['retry',false],['sign-in',true],['email-sent',false],['email-invalid',false],['code-invalid',false],['existing-account',false],['legacy-account',false]]){const e=env({hint:true,hash:'#auth='+value+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,restoreRetried:true})});e.context.localStorage.setItem('otpanda-profile-v1','{}');await e.context.OTPandaSession.ready;assert.equal(e.context.localStorage.getItem('otpanda-session-present'),ends?undefined:'yes',value);assert.equal(e.context.localStorage.getItem('otpanda-profile-v1'),ends?undefined:'{}',value);}});
async function revokedEnv(){const events={},e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),events});await e.context.OTPandaSession.ready;return {e,events,s:e.context.OTPandaSession};}
test('profile cache: another tab signing out revokes this tab, notifies, refuses read and write',async()=>{const {e,events,s}=await revokedEnv();let n=0;s.onProfileRevoked(()=>n++);s.profileWrite('o1',SID_A,'a@example.test');assert.ok(s.profileRead('o1',SID_A));e.context.localStorage.removeItem('otpanda-session-present');e.context.localStorage.setItem('otpanda-session-present','yes');events.storage({key:'otpanda-session-present',newValue:null});assert.equal(n,1);assert.equal(s.profileRevoked(),true);assert.equal(e.context.localStorage.getItem('otpanda-profile-v1'),undefined);assert.equal(s.profileRead('o1',SID_A),'');s.profileWrite('o1',SID_A,'b@example.test');assert.equal(e.context.localStorage.getItem('otpanda-profile-v1'),undefined);events.storage({key:null,newValue:null});assert.equal(n,1);});
test('profile cache: unrelated storage events and still-yes flag do not revoke',async()=>{const {events,s}=await revokedEnv();events.storage({key:'other',newValue:null});events.storage({key:'otpanda-session-present',newValue:'yes'});assert.equal(s.profileRevoked(),false);});
test('profile cache: clear storage event (key null) revokes; starting a sign-in lifts it',async()=>{const {events,s}=await revokedEnv();events.storage({key:null,newValue:null});assert.equal(s.profileRevoked(),true);await s.start('login');assert.equal(s.profileRevoked(),false);});

test('entry rename/account: exact bearer POST, exact fields, only 200 ok:true confirms, no retry',async()=>{const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;const calls=[];let reply={status:200,text:async()=>'{"ok":true}'};e.context.fetch=async(url,o)=>{calls.push({url,o});return reply;};const S=e.context.OTPandaSession;
assert.equal(await S.entryEdit('rename','e1','  New  ',false),'ok');assert.equal(await S.entryEdit('account','e1','me@example.test',false),'ok');assert.equal(await S.entryEdit('account','e1','',true),'ok');
assert.equal(calls.length,3);for(const c of calls){assert.equal(c.o.method,'POST');assert.equal(c.o.credentials,'omit');assert.equal(c.o.redirect,'error');assert.equal(c.o.headers.Authorization,'Bearer '+token);}
assert.equal(calls[0].url,'https://otpanda-api.abrahammurciano.workers.dev/v1/manage/entry/rename');assert.deepEqual(JSON.parse(calls[0].o.body),{entryId:'e1',label:'New'});
assert.equal(calls[1].url,'https://otpanda-api.abrahammurciano.workers.dev/v1/manage/entry/account');assert.deepEqual(JSON.parse(calls[1].o.body),{entryId:'e1',accountName:'me@example.test'});assert.deepEqual(JSON.parse(calls[2].o.body),{entryId:'e1',accountName:null});
for(const bad of [['rename','e1','   '],['rename','e1','x'.repeat(121)],['account','e1','  '],['delete','e1','x'],['rename','','x']])await assert.rejects(S.entryEdit(...bad));assert.equal(calls.length,3);
for(const r of [{status:404,text:async()=>'{"ok":true}'},{status:200,text:async()=>'{}'},{status:500,text:async()=>'{"ok":true}'}]){reply=r;await assert.rejects(S.entryEdit('rename','e1','x',false));}assert.equal(calls.length,6);});

// Native app handoff: Pages keeps the intent across sign-in, then sends only challenge and state to the API approve page.
const NC='A'.repeat(43),NS='b-_'.padEnd(43,'c'),NKEY='otpanda.native.intent.v1',APPROVE='https://otpanda-api.abrahammurciano.workers.dev/auth/native/approve?challenge='+NC+'&state='+NS+'&redirect_uri=https%3A%2F%2Fotpanda-api.abrahammurciano.workers.dev%2Fapp-return';
const launchHash=`#native=1&challenge=${NC}&state=${NS}`;
test('native launch fragment is removed synchronously, kept only as tab-scoped intent, and never navigates before sign-in',async()=>{
  const sv=new Map(),e=env({hash:launchHash,sessionValues:sv,lib:true});
  assert.ok(e.cleaned);await e.context.OTPandaSession.ready;
  assert.equal(e.context.location.hash,'');assert.equal(e.context.location.assigned,undefined);assert.equal(e.calls,0);
  assert.deepEqual(JSON.parse(sv.get(NKEY)),{challenge:NC,state:NS,created:NOW});
  assert.equal(e.context.OTPandaSession.status(),'idle');
});
test('native launch with a remembered session restores first, then goes to the approve page after sign-in',async()=>{
  const sv=new Map(),e=env({hash:launchHash,sessionValues:sv,hint:true,lib:true});
  await e.context.OTPandaSession.ready;
  assert.ok(e.context.location.assigned.startsWith('https://otpanda-api.abrahammurciano.workers.dev/auth/restore?'));
  assert.ok(sv.has(NKEY));
  // The restore comes back to Pages with a normal callback; the saved intent is then used once.
  const back=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),sessionValues:sv,lib:true});
  await back.context.OTPandaSession.ready;
  assert.equal(back.context.OTPandaSession.status(),'restored');
  assert.equal(back.context.location.assigned,APPROVE);
  assert.equal(sv.has(NKEY),false);
});
test('a normal sign-in callback with no native intent never navigates onward',async()=>{
  const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),lib:true});
  await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'restored');assert.equal(e.context.location.assigned,undefined);
});
test('native intent is single use, expires after 10 minutes, and malformed storage is ignored',async()=>{
  const cb={hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})};
  for(const [stored,now,go] of [
    [{challenge:NC,state:NS,created:NOW},NOW,true],
    [{challenge:NC,state:NS,created:NOW-600001},NOW,false],
    [{challenge:NC,state:NS,created:NOW+1},NOW,false],
    [{challenge:NC,state:NS,created:NOW,redirect_uri:'https://evil.example/'},NOW,false],
    [{challenge:NC+'x',state:NS,created:NOW},NOW,false],
  ]){
    const sv=new Map([[NKEY,JSON.stringify(stored)]]),e=env({...cb,sessionValues:sv,now,lib:true});
    await e.context.OTPandaSession.ready;
    assert.equal(e.context.location.assigned,go?APPROVE:undefined,JSON.stringify(stored));
    assert.equal(sv.has(NKEY),false);
  }
  const sv=new Map([[NKEY,'not json']]),e=env({...cb,sessionValues:sv,lib:true});await e.context.OTPandaSession.ready;assert.equal(e.context.location.assigned,undefined);
});
test('malformed or extended native fragments are stripped and store nothing; no redirect is ever accepted',async()=>{
  for(const h of [`#native=1&challenge=${NC}&state=${NS}&redirect_uri=https://evil.example/`,`#native=1&challenge=${NC}`,`#native=2&challenge=${NC}&state=${NS}`,`#native=1&challenge=${NC}&challenge=${NC}&state=${NS}`,`#native=1&challenge=${NC.slice(1)}&state=${NS}`]){
    const sv=new Map([[NKEY,JSON.stringify({challenge:NC,state:NS,created:NOW})]]),e=env({hash:h,sessionValues:sv,lib:true});
    assert.ok(e.cleaned);await e.context.OTPandaSession.ready;
    assert.equal(sv.has(NKEY),false,h);assert.equal(e.context.location.assigned,undefined);assert.equal(e.calls,0);
  }
});
test('native fragment is stripped and ignored when the launch script is absent',async()=>{
  const sv=new Map(),e=env({hash:launchHash,sessionValues:sv});assert.ok(e.cleaned);await e.context.OTPandaSession.ready;assert.equal(sv.has(NKEY),false);assert.equal(e.calls,0);
});
test('native fragment on another path or with a query is stripped and ignored',async()=>{
  for(const o of [{path:'/other/'},{query:'?x=1'}]){
    const sv=new Map(),e=env({hash:launchHash,sessionValues:sv,lib:true,...o});assert.ok(e.cleaned);assert.equal(sv.has(NKEY),false);
  }
});

// Native Google fallback: the app has no Google services, so Pages starts the web Google sign-in itself, once.
const gHash=(extra='')=>`#native=1&challenge=${NC}&state=${NS}&provider=google${extra}`;
test('provider=google with no remembered session starts the web Google sign-in once and keeps the intent',async()=>{
  const sv=new Map(),e=env({hash:gHash(),sessionValues:sv,lib:true});
  await e.context.OTPandaSession.ready;
  const u=new URL(e.context.location.assigned);
  assert.equal(u.origin+u.pathname,'https://otpanda-api.abrahammurciano.workers.dev/auth/google/start');
  assert.equal(u.searchParams.get('remember'),'yes');assert.equal(u.searchParams.get('redirect_uri'),'https://otpanda.github.io/app/');
  assert.deepEqual(JSON.parse(sv.get(NKEY)),{challenge:NC,state:NS,provider:'google',created:NOW,autostarted:true});
  assert.equal(e.context.location.hash,'');
  // A return that fails does not loop: the intent is marked, so the next load does not autostart again.
  const again=env({hash:'',sessionValues:sv,lib:true});await again.context.OTPandaSession.ready;assert.equal(again.context.location.assigned,undefined);
});
test('remember=0 and remember=1 are carried to the Google start; anything else drops the intent',async()=>{
  for(const [x,want] of [['&remember=0','no'],['&remember=1','yes']]){
    const e=env({hash:gHash(x),lib:true});await e.context.OTPandaSession.ready;assert.equal(new URL(e.context.location.assigned).searchParams.get('remember'),want);
  }
  for(const h of [gHash('&remember=2'),gHash('&remember='),gHash('&remember=0&remember=0'),`#native=1&challenge=${NC}&state=${NS}&remember=1`,`#native=1&challenge=${NC}&state=${NS}&provider=apple`,`#native=1&challenge=${NC}&state=${NS}&provider=google&provider=google`]){
    const sv=new Map(),e=env({hash:h,sessionValues:sv,lib:true});await e.context.OTPandaSession.ready;
    assert.equal(sv.has(NKEY),false,h);assert.equal(e.context.location.assigned,undefined,h);
  }
});
test('provider=google with a remembered session uses the unchanged restore, never a fresh Google login',async()=>{
  const e=env({hash:gHash(),hint:true,lib:true});await e.context.OTPandaSession.ready;
  assert.ok(e.context.location.assigned.startsWith('https://otpanda-api.abrahammurciano.workers.dev/auth/restore?'));
});
test('Google fallback round trip ends at the approve page; provider never changes the approve parameters',async()=>{
  const sv=new Map([[NKEY,JSON.stringify({challenge:NC,state:NS,provider:'google',created:NOW,autostarted:true})]]);
  const back=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),sessionValues:sv,lib:true});
  await back.context.OTPandaSession.ready;assert.equal(back.context.location.assigned,APPROVE);assert.equal(sv.has(NKEY),false);
});
test('stored intent with autostarted or remember but no provider is refused',async()=>{
  for(const m of [{challenge:NC,state:NS,created:NOW,autostarted:true},{challenge:NC,state:NS,created:NOW,remember:true},{challenge:NC,state:NS,provider:'google',created:NOW,remember:'1'}]){
    const sv=new Map([[NKEY,JSON.stringify(m)]]),e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),sessionValues:sv,lib:true});
    await e.context.OTPandaSession.ready;assert.equal(e.context.location.assigned,undefined,JSON.stringify(m));
  }
});
test('a failed remembered restore starts the Google fallback once with the chosen remember value, then never again',async()=>{
  const rec=()=>JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,restoreRetried:true});
  for(const [extra,want] of [['','yes'],['&remember=0','no'],['&remember=1','yes']]){
    for(const value of ['sign-in','restart']){
      const sv=new Map([[NKEY,JSON.stringify({challenge:NC,state:NS,provider:'google',...(extra?{remember:extra==='&remember=1'}:{}),created:NOW})]]);
      const e=env({hash:`#auth=${value}&state=${state}`,saved:rec(),sessionValues:sv,lib:true});await e.context.OTPandaSession.ready;
      const u=new URL(e.context.location.assigned);
      assert.equal(u.origin+u.pathname,'https://otpanda-api.abrahammurciano.workers.dev/auth/google/start',value+extra);assert.equal(u.searchParams.get('remember'),want);
      assert.equal(JSON.parse(sv.get(NKEY)).autostarted,true);
      // The Google attempt itself failing returns here and must not start another.
      const again=env({hash:`#auth=${value}&state=${state}`,saved:rec(),sessionValues:sv,lib:true});await again.context.OTPandaSession.ready;
      assert.equal(again.context.location.assigned,undefined);assert.equal(again.context.OTPandaSession.status(),value==='sign-in'?'sign-in-required':'restart');
    }
  }
});
test('a failed restore without a Google intent, or with a plain native intent, goes to the normal chooser',async()=>{
  const rec=JSON.stringify({state,verifier:'v'.repeat(43),created:NOW});
  for(const sv of [new Map(),new Map([[NKEY,JSON.stringify({challenge:NC,state:NS,created:NOW})]])]){
    const e=env({hash:`#auth=sign-in&state=${state}`,saved:rec,sessionValues:sv,lib:true});await e.context.OTPandaSession.ready;
    assert.equal(e.context.location.assigned,undefined);assert.equal(e.context.OTPandaSession.status(),'sign-in-required');
  }
});
test('an invalid restore callback (bad state) also falls back to Google once for a Google intent',async()=>{
  const sv=new Map([[NKEY,JSON.stringify({challenge:NC,state:NS,provider:'google',created:NOW})]]);
  const e=env({hash:'#code='+token+'&state=wrong',saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),sessionValues:sv,lib:true});await e.context.OTPandaSession.ready;
  assert.ok(e.context.location.assigned.startsWith('https://otpanda-api.abrahammurciano.workers.dev/auth/google/start?'));
  assert.equal(e.calls,0);
});

const XKEY='otpanda.extension.intent.v1',XID='abcdefghijklmnopabcdefghijklmnop',XHASH=`#extension=1&challenge=${NC}&redirect=chrome&state=${NS}`;
const XCODE='c'.repeat(43),XRETURN=`https://${XID}.chromiumapp.org/#code=${XCODE}&state=${NS}`;
const xRestored=async(begin,sv=new Map())=>{
  sv.set(XKEY,JSON.stringify({challenge:NC,state:NS,redirect:'chrome',created:NOW}));
  const seen=[];
  const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),sessionValues:sv,lib:true,
    fetchImpl:async(url,o)=>{if(url.endsWith('/auth/exchange'))return {ok:true,text:async()=>JSON.stringify({access:token,accessExpiresAt:NOW+300000})};seen.push({url,o});return begin(url,o);}});
  await e.context.OTPandaSession.ready;return {e,seen,sv};
};
test('extension launch fragment is removed synchronously, stored only as a tab-scoped intent, and never calls begin by itself',async()=>{
  const sv=new Map(),e=env({hash:XHASH,sessionValues:sv,lib:true});
  assert.ok(e.cleaned);await e.context.OTPandaSession.ready;
  assert.equal(e.context.location.hash,'');assert.equal(e.context.location.assigned,undefined);assert.equal(e.calls,0);
  assert.deepEqual(JSON.parse(sv.get(XKEY)),{challenge:NC,state:NS,redirect:'chrome',created:NOW});
  assert.equal(e.context.OTPandaSession.extensionIntent(),'chrome');
});
test('malformed, extended or URL-style extension fragments are stripped and store nothing',async()=>{
  for(const h of [`#extension=1&challenge=${NC}&redirect=https://evil.example/&state=${NS}`,`#extension=1&challenge=${NC}&redirect=chrome&state=${NS}&x=1`,`#extension=1&challenge=${NC}&redirect=chrome`,`#extension=2&challenge=${NC}&redirect=chrome&state=${NS}`,`#extension=1&challenge=${NC}&redirect=Chrome&state=${NS}`,`#extension=1&challenge=${NC}&redirect=chrome&redirect=chrome&state=${NS}`]){
    const sv=new Map([[XKEY,'stale']]),e=env({hash:h,sessionValues:sv,lib:true});assert.ok(e.cleaned);await e.context.OTPandaSession.ready;
    assert.equal(sv.has(XKEY),false,h);assert.equal(e.context.OTPandaSession.extensionIntent(),'');assert.equal(e.context.location.assigned,undefined);
  }
});
test('signed in, the intent alone calls nothing; only extensionConnect calls begin, once, with the confirm literal and no extras',async()=>{
  const {e,seen}=await xRestored(async()=>({ok:true,status:200,text:async()=>JSON.stringify({redirect:XRETURN,expires_at:NOW+60000})}));
  assert.equal(e.context.OTPandaSession.status(),'restored');assert.equal(seen.length,0);assert.equal(e.context.location.assigned,undefined);
  assert.equal(e.context.OTPandaSession.extensionIntent(),'chrome');
  assert.equal(await e.context.OTPandaSession.extensionConnect(),'');
  assert.equal(seen.length,1);assert.equal(seen[0].url,'https://otpanda-api.abrahammurciano.workers.dev/auth/extension/begin');
  assert.equal(seen[0].o.method,'POST');assert.equal(seen[0].o.credentials,'omit');assert.equal(seen[0].o.redirect,'error');assert.equal(seen[0].o.headers.Authorization,'Bearer '+token);
  assert.deepEqual(JSON.parse(seen[0].o.body),{challenge:NC,confirm:true,redirect:'chrome',state:NS});assert.deepEqual(Object.keys(JSON.parse(seen[0].o.body)).sort(),['challenge','confirm','redirect','state']);
  assert.equal(e.context.location.assigned,XRETURN);assert.equal(e.context.OTPandaSession.extensionIntent(),'');
  assert.equal(await e.context.OTPandaSession.extensionConnect(),'expired');assert.equal(seen.length,1);
});
test('extensionConnect refuses unsafe returns and maps failures; cancel and expiry clear the intent',async()=>{
  for(const bad of [`https://evil.example/#code=${XCODE}&state=${NS}`,`https://${XID}.chromiumapp.org/?x=1#code=${XCODE}&state=${NS}`,`https://${XID}.chromiumapp.org/#code=${XCODE}&state=other`.replace('other','z'.repeat(43)),`https://${XID}.chromiumapp.org/#code=${XCODE}&state=${NS}&extra=1`,`http://${XID}.chromiumapp.org/#code=${XCODE}&state=${NS}`,`https://${XID}.chromiumapp.org:8443/#code=${XCODE}&state=${NS}`,`https://${XID}.chromiumapp.org.evil.example/#code=${XCODE}&state=${NS}`,`https://${XID}.chromiumapp.org/x#code=${XCODE}&state=${NS}`]){
    const {e}=await xRestored(async()=>({ok:true,status:200,text:async()=>JSON.stringify({redirect:bad,expires_at:1})}));
    assert.equal(await e.context.OTPandaSession.extensionConnect(),'unavailable',bad);assert.equal(e.context.location.assigned,undefined);assert.equal(e.context.OTPandaSession.extensionIntent(),'');
  }
  const codes={429:'retry',409:'restart',401:'signin',403:'signin',500:'unavailable'};
  for(const [st,reason] of Object.entries(codes)){
    const {e}=await xRestored(async()=>({ok:false,status:Number(st),text:async()=>'{}'}));
    assert.equal(await e.context.OTPandaSession.extensionConnect(),reason);assert.equal(e.context.location.assigned,undefined);
    assert.equal(e.context.OTPandaSession.extensionIntent(),['409','401','403'].includes(st)?'':'chrome','retry keeps the intent except after restart');
  }
  const {e:c}=await xRestored(async()=>assert.fail('no call'));c.context.OTPandaSession.extensionCancel();assert.equal(c.context.OTPandaSession.extensionIntent(),'');assert.equal(await c.context.OTPandaSession.extensionConnect(),'expired');
  const sv=new Map([[XKEY,JSON.stringify({challenge:NC,state:NS,redirect:'chrome',created:NOW-600001})]]);const x=env({sessionValues:sv,lib:true});await x.context.OTPandaSession.ready;assert.equal(x.context.OTPandaSession.extensionIntent(),'');
});
test('a normal sign-in callback with no extension intent never calls begin',async()=>{
  const {e,seen}=await xRestored(async()=>assert.fail('no call'),new Map());e.context.OTPandaSession.extensionCancel();assert.equal(seen.length,0);assert.equal(e.context.location.assigned,undefined);
});

test('logout and explicit clear remove both pending handoff intents',async()=>{for(const action of ['logout','clear']){const sv=new Map([[NKEY,JSON.stringify({challenge:NC,state:NS,created:NOW})],[XKEY,JSON.stringify({challenge:NC,state:NS,redirect:'chrome',created:NOW})]]);const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),sessionValues:sv,lib:true});await e.context.OTPandaSession.ready;sv.set(NKEY,'pending-native');sv.set(XKEY,'pending-extension');e.context.OTPandaSession[action]();assert.equal(sv.has(NKEY),false);assert.equal(sv.has(XKEY),false);}});
test('a new native or extension launch clears the opposite old tab intent',async()=>{for(const [hash,old] of [[launchHash,XKEY],[XHASH,NKEY]]){const sv=new Map([[old,'stale']]);const e=env({hash,sessionValues:sv,lib:true});await e.context.OTPandaSession.ready;assert.equal(sv.has(old),false);}});

test('signed-out chooser clear retains the intended handoff for another login method',async()=>{const sv=new Map([[XKEY,JSON.stringify({challenge:NC,state:NS,redirect:'chrome',created:NOW})]]);const e=env({sessionValues:sv,lib:true});await e.context.OTPandaSession.ready;e.context.OTPandaSession.clear();assert.equal(e.context.OTPandaSession.extensionIntent(),'chrome');});

test('protectionContinue: single flight, transient failures return retry, 403 throws, repeated checks after approval stay approved',async()=>{
 const p={token,pendingId:'match-request',expiresAt:NOW+600000},e=flowEnv('protection',p);await e.context.OTPandaSession.ready;
 let calls=0,release,mode='approved';e.context.fetch=async()=>{calls++;if(mode==='net')throw new TypeError('offline');if(mode==='429')return{ok:false,status:429,text:async()=>'{}'};if(mode==='403')return{ok:false,status:403,text:async()=>'{}'};await new Promise(r=>release=r);return{ok:true,text:async()=>JSON.stringify({status:mode})};};
 mode='net';assert.equal(await e.context.OTPandaSession.protectionContinue('check'),'retry');mode='429';assert.equal(await e.context.OTPandaSession.protectionContinue('check'),'retry');
 mode='approved';calls=0;const a=e.context.OTPandaSession.protectionContinue('check'),b=e.context.OTPandaSession.protectionContinue('check');await new Promise(r=>setImmediate(r));assert.equal(calls,1,'second check shares the in-flight read');release();assert.equal(await a,'approved');assert.equal(await b,'approved');
 assert.equal(e.context.location.assigned,'https://otpanda-api.abrahammurciano.workers.dev/auth/google/protection/complete#token='+token);
 const first=e.context.location.assigned;e.context.location.assigned=undefined;assert.equal(await e.context.OTPandaSession.protectionContinue('check'),'approved');assert.equal(e.context.location.assigned,undefined,'no second navigation');assert.equal(calls,1);
 const f=flowEnv('protection',p);await f.context.OTPandaSession.ready;f.context.fetch=async()=>({ok:false,status:403,text:async()=>'{}'});await assert.rejects(()=>f.context.OTPandaSession.protectionContinue('check'),/Start sign-in again/);
});

test('protection completion: navigation is repeated if the page is still here after 45s, never within 45s, and nothing consumes twice client-side',async()=>{
 const p={token,pendingId:'match-request',expiresAt:NOW+600000},e=flowEnv('protection',p);await e.context.OTPandaSession.ready;
 e.context.fetch=async()=>({ok:true,status:200,text:async()=>'{"status":"approved"}'});
 const D=e.context.Date,realNow=D.now;let t=realNow();D.now=()=>t;
 try{
  assert.equal(await e.context.OTPandaSession.protectionContinue('check'),'approved');const url=e.context.location.assigned;assert.ok(url);
  e.context.location.assigned=undefined;assert.equal(await e.context.OTPandaSession.protectionContinue('check'),'approved');assert.equal(e.context.location.assigned,undefined);
  t+=11000;assert.equal(await e.context.OTPandaSession.protectionContinue('check'),'approved');assert.equal(e.context.location.assigned,undefined);t+=35000;assert.equal(await e.context.OTPandaSession.protectionContinue('check'),'approved');assert.equal(e.context.location.assigned,url,'one repeat after45s');e.context.location.assigned=undefined;t+=46000;assert.equal(await e.context.OTPandaSession.protectionContinue('check'),'approved');assert.equal(e.context.location.assigned,undefined,'no third navigation');
  assert.equal(e.context.OTPandaSession.pendingLabel(),p.pendingId.slice(0,0),'pending kept until the page actually leaves');
 }finally{D.now=realNow;}
});

test('slow protection completion consumed status403 remains quiet after recent navigation',async()=>{const p={token,pendingId:'match-request',expiresAt:NOW+600000},e=flowEnv('protection',p);await e.context.OTPandaSession.ready;e.context.fetch=async()=>({ok:true,status:200,text:async()=>'\{"status":"approved"\}'});let t=NOW;e.context.Date.now=()=>t;await e.context.OTPandaSession.protectionContinue('check');e.context.fetch=async()=>({ok:false,status:403,text:async()=>'{}'});t+=46000;assert.equal(await e.context.OTPandaSession.protectionContinue('check'),'approved');});


test('no-WebSocket fallback: immediate visible catchup, automatic approval, transient backoff and terminal cleanup',async()=>{
 const p={token,pendingId:'match-request',expiresAt:NOW+600000},e=flowEnv('protection',p);await e.context.OTPandaSession.ready;
 const timers=[];e.context.setTimeout=(f,ms)=>{timers.push({f,ms});return timers.length;};e.context.clearTimeout=()=>{};
 e.context.WebSocket=undefined;// environment without WebSocket: the 30 s poll is the whole mechanism
 let mode='waiting',reads=0;e.context.fetch=async(url,o)=>{reads++;assert.equal(url,'https://otpanda-api.abrahammurciano.workers.dev/auth/google/protection/status');assert.equal(o.credentials,'omit');assert.equal(o.headers['X-OTPanda-Pending'],token);return {ok:mode!=='429'&&mode!=='403',status:mode==='429'?429:mode==='403'?403:200,text:async()=>JSON.stringify({status:mode})};};
 const seen=[],stop=e.context.OTPandaSession.protectionWatch(r=>seen.push(r));await new Promise(r=>setImmediate(r));assert.equal(reads,1);
 const next=()=>timers.at(-1);assert.ok(next().ms>=24000&&next().ms<=36000);
 for(let i=0;i<30;i++){const t=next();timers.length=0;await t.f();assert.ok(next());}assert.equal(reads,31);
 mode='429';let t=next();timers.length=0;await t.f();assert.ok(next().ms>=48000&&next().ms<=72000);
 mode='approved';t=next();timers.length=0;await t.f();assert.deepEqual(seen,['changed']);const before=reads;await next().f();assert.equal(reads,before);assert.deepEqual(seen,['changed','changed']);stop();
 const f=flowEnv('protection',p);await f.context.OTPandaSession.ready;const closed=[];f.context.fetch=async()=>({status:403,ok:false,text:async()=>'{}'});f.context.OTPandaSession.protectionWatch(x=>closed.push(x));await new Promise(r=>setImmediate(r));assert.deepEqual(closed,['closed']);
});

test('poll-only waiting: hidden skips, visibility coalesces, clear and expiry stop reads',async()=>{
 const p={token,pendingId:'match-request',expiresAt:NOW+600000},e=flowEnv('protection',p);await e.context.OTPandaSession.ready;
 const timers=[],listeners=[];e.context.setTimeout=(f,ms)=>{timers.push({f,ms});return timers.length;};e.context.clearTimeout=()=>{};
 const doc={hidden:true,addEventListener:(n,f)=>listeners.push(f),removeEventListener(){}};e.context.document=doc;
 let reads=0;e.context.fetch=async()=>{reads++;return{ok:true,status:200,text:async()=>' {"status":"waiting"} '};};
 e.context.OTPandaSession.protectionWatch(()=>{});await new Promise(r=>setImmediate(r));assert.equal(reads,0);
 doc.hidden=false;for(let i=0;i<80;i++)listeners[0]();await new Promise(r=>setImmediate(r));assert.equal(reads,1);
 const poll=timers.filter(t=>t.ms>=24000&&t.ms<=36000).at(-1);e.context.OTPandaSession.clear();await poll.f();assert.equal(reads,1);
 const f=flowEnv('protection',p);await f.context.OTPandaSession.ready;const t=[],seen=[];f.context.setTimeout=(fn,ms)=>{t.push({fn,ms});return t.length;};f.context.clearTimeout=()=>{};f.context.fetch=async()=>({ok:true,status:200,text:async()=>' {"status":"waiting"} '});f.context.OTPandaSession.protectionWatch(r=>seen.push(r));await new Promise(r=>setImmediate(r));t.find(x=>x.ms===600000).fn();assert.deepEqual(seen,['closed']);
});


test('poll-only approved retry survives hidden to visible without another status read',async()=>{
 const p={token,pendingId:'match-request',expiresAt:NOW+600000},e=flowEnv('protection',p);await e.context.OTPandaSession.ready;
 const timers=[],listeners=[],doc={hidden:false,addEventListener:(n,f)=>listeners.push(f),removeEventListener(){}};e.context.document=doc;e.context.setTimeout=(f,ms)=>{timers.push({f,ms});return timers.length;};e.context.clearTimeout=()=>{};
 let reads=0;e.context.fetch=async()=>{reads++;return {ok:true,status:200,text:async()=>' {"status":"approved"} '};};const seen=[];e.context.OTPandaSession.protectionWatch(x=>seen.push(x));await new Promise(r=>setImmediate(r));assert.deepEqual(seen,['changed']);assert.equal(reads,1);
 doc.hidden=true;listeners[0]();await timers.at(-1).f();const before=timers.length;
 doc.hidden=false;listeners[0]();assert.equal(reads,1);assert.ok(timers.length>before);assert.ok(seen.length>=2);const n=seen.length;await timers.at(-1).f();assert.equal(seen.length,n+1);assert.equal(reads,1);
});
test('auth navigation UI latch waits, returns from BFCache, and times out without auth retries',async()=>{
 const events={},e=env({events});await e.context.OTPandaSession.ready;
 let fire,cleared=0;e.context.setTimeout=(f,ms)=>{assert.equal(ms,15000);fire=f;return 1;};e.context.clearTimeout=()=>cleared++;
 let done=false;const pending=e.context.OTPandaSession.waitForAuthNavigation().then(()=>done=true);
 await Promise.resolve();assert.equal(done,false);events.pageshow({persisted:false});await Promise.resolve();assert.equal(done,false);events.pageshow({persisted:true});await pending;assert.equal(done,true);assert.equal(cleared,1);
 const failed=e.context.OTPandaSession.waitForAuthNavigation();fire();await assert.rejects(failed,/navigation did not finish/);assert.equal(e.calls,0);
});

test('superseded and unknown routes normalize home without legacy views', async()=>{
 for(const r of ['sources','entries','unassigned','settings/organization','unknown']) {
  const e=env({hash:'#/'+r});await e.context.OTPandaSession.ready;
  assert.equal(e.context.OTPandaNavigation.current(),'codes');
  assert.equal(e.context.location.hash,'#/codes');assert.equal(e.calls,0);
 }
});

test('stable Details routes restore and malformed IDs normalize home',async()=>{
 for(const r of ['accounts/YQ','unassigned-details/c3Jj/ZXZlbnQ']){const e=env({hash:'#/'+r});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaNavigation.current(),r);}
 for(const r of ['accounts/AA','accounts/YQ==','accounts/_w','accounts/YR','unassigned-details/YQ']){const e=env({hash:'#/'+r});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaNavigation.current(),'codes');assert.equal(e.context.location.hash,'#/codes');}
});

// Invite secrets stay in the host closure, never the route or storage.
test('invite capture strips synchronously, continuation is tab-only and cleared on dismiss',async()=>{
 const secret='A'.repeat(43),storage=new Map(),e=env({sharing:true,hash:'#/invite/'+secret,sessionValues:storage});
 assert.equal(e.context.location.hash,'#/invite');assert.equal(e.context.OTPandaNavigation.current(),'invite');
 assert.equal(e.context.OTPandaSession.invitePending(),true);assert.equal(e.calls,0);
 assert.equal(JSON.parse(storage.get('otpanda.invite.tab.v1')).token,secret);assert.equal(storage.has('otpanda.route.tab.v1'),false);
 e.context.OTPandaSession.inviteDismiss();assert.equal(e.context.OTPandaSession.invitePending(),false);
});
test('malformed invite stripped and unsigned acceptance refuses without sending',async()=>{
 for(const secret of ['short','A'.repeat(513),'A'.repeat(32)+'?x=1']){const e=env({sharing:true,hash:'#/invite/'+secret});assert.equal(e.context.location.hash,'#/invite');assert.equal(e.context.OTPandaSession.invitePending(),false);assert.equal((await e.context.OTPandaSession.inviteAccept()).status,404);assert.equal(e.calls,0);}
 const e=env({hash:'#/invite/'+'A'.repeat(43)});assert.equal(e.context.OTPandaSession.invitePending(),true);assert.equal((await e.context.OTPandaSession.inviteAccept()).status,404);
});
test('authenticated invite accepts once, clears before send, drops late response on logout',async()=>{
 const events={},e=env({sharing:true,events,hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;
 e.context.location.hash='#/invite/'+'B'.repeat(43);events.hashchange();assert.equal(e.context.OTPandaSession.invitePending(),true);
 let sends=0,release;e.context.fetch=async(url,o)=>{sends++;assert.equal(e.context.OTPandaSession.invitePending(),false);assert.equal(url,'https://otpanda-api.abrahammurciano.workers.dev/v1/manage/sharing/invite/accept');assert.equal(o.credentials,'omit');assert.equal(o.redirect,'error');assert.equal(o.headers.Authorization,'Bearer '+token);assert.equal(JSON.parse(o.body).token,'B'.repeat(43));return new Promise(r=>release=()=>r({status:200,text:async()=>'{}'}));};
 const pending=e.context.OTPandaSession.inviteAccept();while(!release)await new Promise(r=>setImmediate(r));assert.equal((await e.context.OTPandaSession.inviteAccept()).status,404);e.context.OTPandaSession.clear();release();assert.equal((await pending).body,'{}');assert.equal(sends,1);
});

test('invite survives restore only in separate tab continuation, not PKCE record',async()=>{
 const secret='C'.repeat(43),e=env({sharing:true,hash:'#/invite/'+secret,hint:true});await e.context.OTPandaSession.ready;
 assert.equal(e.context.OTPandaSession.invitePending(),false);assert.ok(!e.stored.includes(secret));assert.ok(!e.context.location.assigned.includes(secret));
});
test('invite bound session identity change clears without accepting',async()=>{
 const events={},e=env({sharing:true,events,hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;e.context.location.hash='#/invite/'+'D'.repeat(43);events.hashchange();let n=0;
 e.context.fetch=async()=>({status:200,text:async()=>JSON.stringify({ownerId:++n===1?'owner1':'owner2',sessionId:'a'.repeat(64)})});
 await e.context.OTPandaSession.read('/v1/manage/session?view=cache-v1');assert.equal(e.context.OTPandaSession.invitePending(),true);
 await e.context.OTPandaSession.read('/v1/manage/session?view=cache-v1');assert.equal(e.context.OTPandaSession.invitePending(),false);
});

test('hung acceptance times out with unknown result, consumed token cannot resend',async()=>{
 const events={},e=env({sharing:true,events,hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;e.context.location.hash='#/invite/'+'E'.repeat(43);events.hashchange();let aborted=false;
 e.context.setTimeout=f=>setImmediate(f);e.context.clearTimeout=clearImmediate;
 e.context.fetch=async(u,o)=>{o.signal.addEventListener('abort',()=>aborted=true);return new Promise(()=>{});};
 assert.equal((await e.context.OTPandaSession.inviteAccept()).status,503);assert.equal(aborted,true);assert.equal(e.context.OTPandaSession.invitePending(),false);assert.equal((await e.context.OTPandaSession.inviteAccept()).status,404);
});

test('browser owner management uses bounded host bearer and epoch, never accept or machine reader',async()=>{
 const e=env({sharing:true,hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;const host=e.context.OTPandaSession,epoch=host.sharingEpoch();let n=0;
 e.context.fetch=async(url,o)=>{n++;assert.equal(url,'https://otpanda-api.abrahammurciano.workers.dev/v1/manage/sharing/invite/list');assert.equal(o.headers.Authorization,'Bearer '+token);assert.equal(o.credentials,'omit');assert.equal(o.redirect,'error');assert.equal(o.method,'POST');return {status:200,text:async()=>' {"invites":[]}' };};
 assert.equal((await host.sharingPost('/v1/manage/sharing/invite/list','{}',epoch)).status,200);
 for(const path of ['/v1/manage/sharing/invite/accept','/v1/machine/code'])await assert.rejects(host.sharingPost(path,'{}',epoch));
 assert.equal((await host.sharingPost('/v1/manage/sharing/invite/list','{}',epoch+1)).status,503);assert.equal(n,1);
 let release;e.context.fetch=()=>new Promise(r=>release=()=>r({status:200,text:async()=>' {"token":"synthetic"}'}));
 const result=host.sharingPost('/v1/manage/sharing/invite/create','{}',epoch);while(!release)await new Promise(r=>setImmediate(r));host.clear();release();assert.equal((await result).body,'{}');
});
test('planned browser sharing is available without an opt-in host flag',async()=>{
 const e=env();assert.equal(e.context.OTPandaSession.sharingAvailable(),true);
});
test('browser host reports sharing capability after the session pauses',async()=>{
 const e=env({sharing:true,hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});
 const host=e.context.OTPandaSession;
 await host.ready;
 assert.equal(host.status(),'restored');
 assert.equal(host.sharingAvailable(),true);
 e.context.Date={now:()=>NOW+300000};
 assert.equal(host.access(),undefined);
 assert.equal(host.status(),'session-paused');
 assert.equal(host.sharingAvailable(),true);
 assert.equal(e.calls,1);
});
test('actual browser host management calls opt-in identity runtime for lost invite recovery', {skip:!process.env.SHARING_RUNTIME_FIXTURE},async()=>{
 const {spawn}=require('node:child_process'),{createInterface}=require('node:readline');
 const child=spawn('node',[process.env.SHARING_RUNTIME_FIXTURE]),lines=createInterface({input:child.stdout})[Symbol.asyncIterator]();let stderr='';child.stderr.on('data',x=>stderr+=x);
 const e=env({sharing:true,hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;
 e.context.fetch=async(url,o)=>{child.stdin.write(JSON.stringify({actor:'owner',path:new URL(url).pathname,body:JSON.parse(o.body)})+'\n');const x=await lines.next();if(x.done)throw Error(stderr);const r=JSON.parse(x.value);return {status:r.status,text:async()=>r.body};};
 try{
  const host=e.context.OTPandaSession,epoch=host.sharingEpoch(),call=(p,b)=>host.sharingPost('/v1/manage/sharing/'+p,JSON.stringify(b),epoch);
  assert.equal((await call('invite/create',{mode:'all',entryIds:[],canDelegate:false,ttlSeconds:86400})).status,200); // discard token
  const pending=JSON.parse((await call('invite/list',{})).body).invites;assert.equal(pending.length,1);assert.equal('token' in pending[0],false);
  assert.equal((await call('invite/revoke',{inviteId:pending[0].inviteId})).status,200);
  assert.equal(JSON.parse((await call('invite/list',{})).body).invites.length,0);
 }finally{child.stdin.end();await new Promise(r=>child.on('exit',r));}
});

test('real export filenames download with deferred revoke and no host plaintext retention',async()=>{
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;
 let made=0,clicked=0,removed=0;const timers=[],revoked=[];
 e.context.Blob=class{constructor(parts,options){assert.equal(parts[0],'synthetic-key');assert.equal(options.type,'application/octet-stream');made++;}};
 e.context.URL.createObjectURL=()=> 'blob:synthetic';e.context.URL.revokeObjectURL=u=>revoked.push(u);
 e.context.document={body:{append(){}},createElement(){return{click(){clicked++;},remove(){removed++;}};}};
 e.context.setTimeout=(fn,ms)=>{assert.equal(ms,5000);timers.push(fn);};
 const epoch=e.context.OTPandaSession.importEpoch();
 for(const name of ['otpanda-keys.txt','otpanda-aegis.json','otpanda-bitwarden.json','otpanda-bitwarden.csv'])assert.equal(await e.context.OTPandaSession.exportDownload(name,'synthetic-key',epoch),true);
 assert.equal(made,4);assert.equal(clicked,4);assert.equal(removed,4);assert.equal(revoked.length,0);timers.forEach(fn=>fn());assert.equal(revoked.length,4);
 assert.ok(!JSON.stringify(e.context.OTPandaSession).includes('synthetic-key'));assert.ok(!String(e.stored).includes('synthetic-key'));
 await assert.rejects(e.context.OTPandaSession.exportDownload('../keys.txt','synthetic-key',epoch));
 e.context.OTPandaSession.clear();await assert.rejects(e.context.OTPandaSession.exportDownload('otpanda-keys.txt','synthetic-key',epoch));assert.equal(made,4);
});
test('explicit opened invite survives signup PKCE callback and is autoaccepted once',async()=>{
 const secret='S'.repeat(43),storage=new Map(),first=env({sharing:true,hash:'#/invite/'+secret,sessionValues:storage});
 await first.context.OTPandaSession.start('signup');const saved=first.stored,p=JSON.parse(saved);assert.equal(p.inviteContinuation,true);assert.equal(p.inviteAuto,true);assert.ok(!saved.includes(secret));
 const second=env({sharing:true,hash:'#code='+token+'&state='+p.state,saved,sessionValues:storage});await second.context.OTPandaSession.ready;
 assert.equal(second.context.OTPandaSession.inviteAutoAccept(),true);assert.equal(second.context.OTPandaSession.inviteAutoAccept(),false);assert.equal(second.context.OTPandaNavigation.current(),'invite');let calls=0;second.context.fetch=async(u,o)=>{calls++;assert.equal(JSON.parse(o.body).token,secret);return {status:200,text:async()=>'{}'};};assert.equal((await second.context.OTPandaSession.inviteAccept()).status,200);assert.equal(storage.has('otpanda.invite.tab.v1'),false);assert.equal((await second.context.OTPandaSession.inviteAccept()).status,404);assert.equal(calls,1);
});
test('invite continuation cannot be restored without bound PKCE state; scan uses exact token',async()=>{
 const storage=new Map([['otpanda.invite.tab.v1',JSON.stringify({token:'T'.repeat(43),created:NOW})]]);const e=env({sharing:true,sessionValues:storage});e.context.history.pushState=e.context.history.replaceState;assert.equal(e.context.OTPandaSession.invitePending(),false);assert.equal(e.context.OTPandaSession.inviteOpen('short'),false);assert.equal(e.context.OTPandaSession.inviteOpen('U'.repeat(43)),true);assert.equal(e.context.OTPandaNavigation.current(),'invite');e.context.OTPandaSession.clear();assert.equal(e.context.OTPandaSession.invitePending(),false);assert.equal(storage.has('otpanda.invite.tab.v1'),false);
});

test('existing-account signup outcome clears signup-only autoaccept flag',async()=>{
 const storage=new Map([['otpanda.invite.tab.v1',JSON.stringify({token:'W'.repeat(43),created:NOW})]]);
 const e=env({sharing:true,hash:'#auth=existing-account&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,inviteContinuation:true,inviteAuto:true}),sessionValues:storage});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'existing-account');assert.equal(e.context.OTPandaSession.inviteAutoAccept(),false);
});

test('entry removal exact bodies and no ambiguous retry',async()=>{const e=await restoredEnv(),s=e.context.OTPandaSession,calls=[];e.context.fetch=async(url,o)=>{calls.push({url,o});return{status:200,text:async()=>JSON.stringify({ok:true})};};for(const kind of ['delete','remove']){assert.equal(await s.entryEdit(kind,'e1',''),'ok');const c=calls.at(-1);assert.equal(c.url,'https://otpanda-api.abrahammurciano.workers.dev/v1/manage/entry/'+kind);assert.deepEqual(JSON.parse(c.o.body),{entryId:'e1'});assert.equal(c.o.credentials,'omit');}e.context.fetch=async()=>{calls.push('ambiguous');throw Error('connection lost');};await assert.rejects(s.entryEdit('delete','e1',''));assert.equal(calls.length,3);});

test('recently deleted read and restore use exact routes and never retry',async()=>{
 const e=await restoredEnv(),s=e.context.OTPandaSession,calls=[];
 e.context.fetch=async(url,o)=>{calls.push({url,o});return{status:200,text:async()=>JSON.stringify({entries:[],ok:true})};};
 assert.equal(await s.entryBin(),'{"entries":[],"ok":true}');
 const b=calls.at(-1);
 assert.equal(b.url,'https://otpanda-api.abrahammurciano.workers.dev/v1/manage/entry/bin');
 assert.equal(b.o.method,'POST');assert.equal(b.o.credentials,'omit');assert.equal(b.o.redirect,'error');assert.deepEqual(JSON.parse(b.o.body),{});
 assert.equal(await s.entryRestore('e1'),'ok');
 const r=calls.at(-1);
 assert.equal(r.url,'https://otpanda-api.abrahammurciano.workers.dev/v1/manage/entry/restore');
 assert.equal(r.o.method,'POST');assert.equal(r.o.credentials,'omit');assert.deepEqual(JSON.parse(r.o.body),{entryId:'e1'});
 await assert.rejects(s.entryRestore('bad id'),'an id the route could not accept never reaches the network');
 assert.equal(calls.length,2);
 e.context.fetch=async()=>{calls.push('ambiguous');throw Error('connection lost');};
 await assert.rejects(s.entryRestore('e1'));
 assert.equal(calls.length,3,'no retry after an ambiguous answer');
 e.context.fetch=async()=>({status:200,text:async()=>JSON.stringify({ok:false})});
 await assert.rejects(s.entryRestore('e1'),'a 200 that does not say ok is not a restore');
 e.context.fetch=async()=>({status:503,text:async()=>'{}'});
 await assert.rejects(s.entryBin(),'a refused bin read is an error, never an empty bin');
});

const DKEY='otpanda.desktop.intent.v1',DR='http://127.0.0.1:49217/cb/'+'d'.repeat(32),DC='D'.repeat(43),DS='S'.repeat(43);
const dHash='#'+new URLSearchParams({desktop:'1',challenge:DC,state:DS,redirect_uri:DR});
async function dRestored(fetchImpl){const sv=new Map([[DKEY,JSON.stringify({challenge:DC,state:DS,redirect_uri:DR,created:NOW})]]);const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),sessionValues:sv,lib:true});await e.context.OTPandaSession.ready;e.context.fetch=fetchImpl;return e;}
test('desktop launch is stripped synchronously and never auto-connects',async()=>{const e=env({hash:dHash,lib:true});assert.ok(e.cleaned);await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.desktopIntent(),'desktop');assert.equal(e.calls,0);assert.equal(e.context.location.assigned,undefined);});
test('desktop explicit Connect uses v2 shape and exact loopback response',async()=>{let calls=0;const e=await dRestored(async(url,o)=>{calls++;assert.equal(url,'https://otpanda-api.abrahammurciano.workers.dev/auth/desktop/begin');assert.equal(o.credentials,'omit');assert.equal(o.redirect,'error');assert.equal(o.headers.Authorization,'Bearer '+token);assert.deepEqual(JSON.parse(o.body),{challenge:DC,state:DS,redirect_uri:DR,confirm:true});return {ok:true,text:async()=>JSON.stringify({redirect:DR+'?code='+DC+'&state='+DS,expires_at:NOW+60000})};});assert.equal(await e.context.OTPandaSession.desktopConnect(),'');assert.equal(calls,1);assert.equal(e.context.location.assigned,DR+'?code='+DC+'&state='+DS);assert.equal(await e.context.OTPandaSession.desktopConnect(),'expired');});
test('desktop cancel during begin prevents late navigation',async()=>{let release;const e=await dRestored(()=>new Promise(r=>release=()=>r({ok:true,text:async()=>JSON.stringify({redirect:DR+'?code='+DC+'&state='+DS})})));const f=e.context.OTPandaSession.desktopConnect();while(!release)await new Promise(r=>setImmediate(r));e.context.OTPandaSession.desktopCancel();release();assert.equal(await f,'unavailable');assert.equal(e.context.location.assigned,undefined);});
test('desktop callback cannot redirect to another port or wrong state',async()=>{for(const redirect of [DR.replace(':49217',':49218')+'?code='+DC+'&state='+DS,DR+'?code='+DC+'&state='+DC]){const e=await dRestored(async()=>({ok:true,text:async()=>JSON.stringify({redirect})}));assert.equal(await e.context.OTPandaSession.desktopConnect(),'unavailable');assert.equal(e.context.location.assigned,undefined);}});

test('Google presentation action survives only the matching callback exchange and clears on completion',async()=>{
 const e=env();await e.context.OTPandaSession.start('google');const saved=e.stored;
 assert.equal(JSON.parse(saved).action,'google');
 const other=env({hash:'#code='+token+'&state='+JSON.parse(saved).state,saved});
 assert.equal(other.context.OTPandaSession.authFailure(),'');
 await other.context.OTPandaSession.ready;
 assert.equal(other.context.OTPandaSession.authPendingAction(),'');
 assert.equal(other.context.OTPandaSession.status(),'restored');
});
test('callback failures are classified without secrets and clear on a fresh start',async()=>{
 for(const [patch,reason] of [[{saved:undefined},'missing-attempt'],[{now:NOW+300001},'expired'],[{fetchImpl:async()=>({ok:false,status:503})},'service-unavailable'],[{fetchImpl:async()=>{throw Error('private transport detail');}},'exchange-unavailable']]){
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,action:'google'}),...patch});
 await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'sign-in-required');assert.equal(e.context.OTPandaSession.authFailure(),reason);assert.equal(e.context.OTPandaSession.authPendingAction(),'');
 await e.context.OTPandaSession.start('google');assert.equal(e.context.OTPandaSession.authFailure(),'');
 }
 const cold=env();assert.equal(cold.context.OTPandaSession.authPendingAction(),'');assert.equal(cold.context.OTPandaSession.authFailure(),'');
});

test('automatic passkey verification transport error is visible as a safe classification',async()=>{
 const e=loginEnv();await e.context.OTPandaSession.ready;e.context.navigator={credentials:{get:async()=>credential()}};e.context.fetch=async()=>{throw Error('private network details');};await e.context.OTPandaSession.passkey(true);assert.equal(e.context.OTPandaSession.status(),'sign-in-required');assert.equal(e.context.OTPandaSession.authFailure(),'verification-unavailable');
});

test('known Google action is retained during blocked exchange, with no cold-load inference',async()=>{
 let release;const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,action:'google'}),fetchImpl:()=>new Promise(r=>release=()=>r({ok:true,text:async()=>JSON.stringify({access:token,accessExpiresAt:NOW+300000})}))});
 while(!release)await new Promise(r=>setImmediate(r));assert.equal(e.context.OTPandaSession.authPendingAction(),'google');release();await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.authPendingAction(),'');
 const wrong=env({hash:'#code='+token+'&state=wrong',saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,action:'google'})});await wrong.context.OTPandaSession.ready;assert.equal(wrong.context.OTPandaSession.authPendingAction(),'');assert.equal(wrong.calls,0);
});

test('Google navigation presentation never sticks when location navigation throws',async()=>{
 const e=env();e.context.location.assign=()=>{throw Error('navigation prevented');};await assert.rejects(e.context.OTPandaSession.start('google'));assert.equal(e.context.OTPandaSession.authPendingAction(),'');
});

// A browser must describe itself without opening Account & security first.
test('successful callback describes current browser in background, without recovery/status',async()=>{
 let described=0,caps;
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),recoveryFactory:c=>{caps=c;return {describeSelf:async()=>{assert.equal(c.access(),token);described++;return new Promise(()=>{});}}}});
 await e.context.OTPandaSession.ready;
 assert.equal(described,1);assert.equal(e.context.OTPandaSession.status(),'restored');assert.equal(e.calls,1);
});
test('refused callback never describes a missing session',async()=>{
 let described=0;
 const e=env({hash:'#code='+token+'&state=wrong',saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),recoveryFactory:()=>({describeSelf:async()=>{described++;}})});
 await e.context.OTPandaSession.ready;assert.equal(described,0);
});

for(const rejection of ['sync','async'])test('metadata '+rejection+' failure never destroys a validated session',async()=>{
 const describeSelf=rejection==='sync'?()=>{throw Error('metadata');}:async()=>{throw Error('metadata');};
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),recoveryFactory:()=>({describeSelf})});
 await e.context.OTPandaSession.ready;await new Promise(r=>setImmediate(r));
 assert.equal(e.context.OTPandaSession.status(),'restored');assert.equal(e.context.OTPandaSession.access(),token);
});

test('phone session renewal without a first-party cookie deadline accepts the next signed chain',async()=>{
 const e=env();await e.context.OTPandaSession.ready;
 const key=await e.context.crypto.subtle.generateKey({name:'ECDSA',namedCurve:'P-256'},false,['sign','verify']);
 const pub=Buffer.from(await e.context.crypto.subtle.exportKey('raw',key.publicKey)).toString('base64url');
 let durable;const cell={read:async()=>durable,write:async p=>durable=p,clear:async()=>durable=undefined};
 e.context.OTPandaPhoneRequester={create:()=>({withSession:async f=>f(cell),claim:async()=>({exchange:token,verifier:'v'.repeat(43)}),exchangeProfile:async()=>({key:key.privateKey,publicKey:pub}),complete:async()=>{}})};
 e.context.fetch=async()=>({ok:true,text:async()=>JSON.stringify({access:token,accessExpiresAt:NOW+300000,renewal:{lineageId:'lineage_12345',handleId:token.slice(6,18),serverTime:NOW}})});
 await e.context.OTPandaSession.phoneClaim();let clock=NOW+250000;e.context.Date={now:()=>clock};
 const next='otpda_'+'b'.repeat(55);let renews=0;e.context.document={visibilityState:'visible'};
 e.context.fetch=async()=>{renews++;return {ok:true,status:200,text:async()=>JSON.stringify({access:next,accessExpiresAt:clock+300000,renewal:{lineageId:'lineage_12345',handleId:next.slice(6,18),serverTime:clock}})}};
 assert.equal(await e.context.OTPandaSession.maintain(),true);assert.equal(e.context.OTPandaSession.access(),next);
 clock+=1;assert.equal(await e.context.OTPandaSession.maintain(),true);assert.equal(renews,1);assert.equal(e.context.location.assigned,undefined);
});

async function phoneTestSetup(remember=true){
 const e=env();await e.context.OTPandaSession.ready;
 const pair=await e.context.crypto.subtle.generateKey({name:'ECDSA',namedCurve:'P-256'},false,['sign','verify']);
 const pub=Buffer.from(await e.context.crypto.subtle.exportKey('raw',pair.publicKey)).toString('base64url');let durable;
 const cell={read:async()=>durable,write:async p=>durable=p,clear:async()=>durable=undefined};
 e.context.OTPandaPhoneRequester={create:()=>({withSession:async f=>f(cell),claim:async()=>({exchange:token,verifier:'v'.repeat(43)}),exchangeProfile:async()=>({key:pair.privateKey,publicKey:pub}),complete:async()=>{}})};
 e.context.fetch=async()=>({ok:true,status:200,text:async()=>JSON.stringify({access:token,accessExpiresAt:NOW+300000,renewal:{lineageId:'lineage_12345',handleId:token.slice(6,18),serverTime:NOW}})});
 await e.context.OTPandaSession.phoneClaim(remember);return {e,cell,durable:()=>durable,pair};
}
test('phone durable profile contains only nonextractable key and public metadata, no access or grant',async()=>{
 const {e,durable}=await phoneTestSetup();assert.equal(durable().key.extractable,false);assert.equal(JSON.stringify(durable()).includes(token),false);assert.equal(JSON.stringify(durable()).includes('verifier'),false);assert.equal(e.context.OTPandaSession.access(),token);
});
test('phone remember unchecked never persists completed profile and still renews in memory',async()=>{
 const {e,durable}=await phoneTestSetup(false);assert.equal(durable(),undefined);e.context.Date={now:()=>NOW+250000};const next='otpda_'+'b'.repeat(55);
 e.context.fetch=async()=>({ok:true,status:200,text:async()=>JSON.stringify({access:next,accessExpiresAt:NOW+550000,renewal:{lineageId:'lineage_12345',handleId:next.slice(6,18),serverTime:NOW+250000}})});
 assert.equal(await e.context.OTPandaSession.maintain(),true);assert.equal(durable(),undefined);assert.equal(e.context.OTPandaSession.access(),next);
});
test('phone signed stale head catches up once then freshly signs successor, no bearer or cookie',async()=>{
 const {e,durable,pair}=await phoneTestSetup();e.context.Date={now:()=>NOW+250000};const next='otpda_'+'c'.repeat(55),middle='b'.repeat(12);let calls=0;
 e.context.fetch=async(_u,o)=>{calls++;assert.equal(o.credentials,'omit');assert.equal(o.headers.Authorization,undefined);const b=JSON.parse(o.body);assert.equal(b.handle_id,calls===1?token.slice(6,18):middle);const msg=new TextEncoder().encode(['otpanda-renew-resume-v1','POST /auth/renew',b.lineage_id,b.handle_id,String(b.expires_at)].join('\n'));assert.equal(await e.context.crypto.subtle.verify({name:'ECDSA',hash:'SHA-256'},pair.publicKey,Buffer.from(b.signature,'base64url'),msg),true);return {ok:calls===2,status:calls===1?409:200,text:async()=>JSON.stringify(calls===1?{error:'renewed_elsewhere',handleId:middle}:{access:next,accessExpiresAt:NOW+550000,renewal:{lineageId:'lineage_12345',handleId:next.slice(6,18),serverTime:NOW+250000}})};};
 assert.equal(await e.context.OTPandaSession.maintain(),true);assert.equal(calls,2);assert.equal(durable().renewal.handleId,next.slice(6,18));assert.equal(e.context.OTPandaSession.access(),next);
});
test('phone logout epoch blocks late renewal from adopting access',async()=>{
 const {e}=await phoneTestSetup();e.context.Date={now:()=>NOW+250000};let release;e.context.fetch=async()=>new Promise(r=>release=r);const p=e.context.OTPandaSession.maintain();while(!release)await new Promise(r=>setImmediate(r));e.context.OTPandaSession.logout();release({ok:true,status:200,text:async()=>JSON.stringify({access:token,accessExpiresAt:NOW+550000,renewal:{lineageId:'lineage_12345',handleId:token.slice(6,18),serverTime:NOW+250000}})});assert.equal(await p,false);assert.equal(e.context.OTPandaSession.access(),undefined);
});

test('phone logout confirms only204, always clears local profile for401and offline',async()=>{
 for(const code of [204,401,503]){const {e,durable}=await phoneTestSetup();e.context.fetch=async(_u,o)=>{assert.equal(o.method,'POST');assert.equal(o.headers['Content-Type'],undefined);assert.equal(o.body,undefined);return {status:code};};assert.equal(await e.context.OTPandaSession.logoutAndWait(),code===204);await new Promise(r=>setImmediate(r));assert.equal(durable(),undefined);assert.equal(e.context.OTPandaSession.access(),undefined);assert.equal(e.context.OTPandaSession.status(),code===204?'signed-out':'logout-incomplete');}
});
// Cross-tab restore serialization: one first-party restore in flight per browser.
const LEASE='otpanda.restore.lease.v1',sleep=ms=>new Promise(r=>setTimeout(r,ms));
const hold=(e,owner='other-tab')=>e.context.localStorage.setItem(LEASE,JSON.stringify({owner,until:e.context.Date.now()+15000}));
const lease=e=>{const v=e.context.localStorage.getItem(LEASE);return v?JSON.parse(v):undefined;};
test('startup auto-restore waits while another tab restores, then restores once with the hint kept',async()=>{
 const e=env({hint:true});hold(e);await sleep(700);assert.equal(e.context.location.assigned,undefined);assert.equal(e.stored,undefined);
 e.context.localStorage.removeItem(LEASE);await e.context.OTPandaSession.ready;assert.match(e.context.location.assigned,/\/auth\/restore\?/);assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes');
 assert.equal(lease(e).owner,new URL(e.context.location.assigned).searchParams.get('state'));
});
test('startup auto-restore that lost the race does not navigate if the hint was cleared meanwhile',async()=>{
 const e=env({hint:true});hold(e);await sleep(300);e.context.localStorage.removeItem('otpanda-session-present');e.context.localStorage.removeItem(LEASE);await e.context.OTPandaSession.ready;
 assert.equal(e.context.location.assigned,undefined);assert.equal(e.context.OTPandaSession.status(),'sign-in-required');
});
test('explicit restore waits for the tab in flight',async()=>{
 const e=env();await e.context.OTPandaSession.ready;hold(e);const p=e.context.OTPandaSession.start('restore');await sleep(700);assert.equal(e.context.location.assigned,undefined);
 e.context.localStorage.removeItem(LEASE);await p;assert.match(e.context.location.assigned,/\/auth\/restore\?/);
});
test('signed renewal fallback waits for the tab in flight',async()=>{
 const e=await renewingEnv();e.setClock(NOW+250000);await e.context.OTPandaSession.maintain();e.setClock(NOW+300000);await e.context.OTPandaSession.maintain();refuseRenew(e);
 const r1=await e.context.OTPandaSession.read('/v1/manage/entries');assert.equal(r1.status,503);assert.equal(e.context.location.assigned,undefined,'first read');hold(e);const r=e.context.OTPandaSession.read('/v1/manage/entries');await sleep(700);assert.equal(e.context.location.assigned,undefined);
 e.context.localStorage.removeItem(LEASE);await r;assert.ok(e.context.location.assigned.includes('/auth/restore?'));
});
test('first transient restart or retry answer restores once more, waits its turn and keeps the hint',async()=>{
 for(const value of ['restart','retry']){
  const e=env({hint:true,hash:'#auth='+value+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});hold(e);
  await sleep(2600);assert.equal(e.context.location.assigned,undefined,value);assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes',value);
  e.context.localStorage.removeItem(LEASE);await e.context.OTPandaSession.ready;assert.match(e.context.location.assigned,/\/auth\/restore\?/,value);
  assert.equal(JSON.parse(e.stored).restoreRetried,true);assert.equal(e.context.localStorage.getItem('otpanda-session-present'),'yes',value);
 }
});
test('exhausted transient answer shows interrupted without clearing hint or profile; a server sign-in answer does clear them',async()=>{
 for(const [value,kept] of [['restart',true],['retry',true],['sign-in',false]]){
  const e=env({hint:true,hash:'#auth='+value+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,restoreRetried:true})});e.context.localStorage.setItem('otpanda-profile-v1','{}');await e.context.OTPandaSession.ready;
  assert.equal(e.context.location.assigned,undefined);assert.equal(e.context.localStorage.getItem('otpanda-session-present'),kept?'yes':undefined,value);assert.equal(e.context.localStorage.getItem('otpanda-profile-v1'),kept?'{}':undefined,value);
 }
});
test('a validated return releases only its own lease; unbound or foreign returns leave another tab lease alone',async()=>{
 const rec=JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,restoreRetried:true});
 const own=env({hash:'#auth=restart&state='+state,saved:rec});hold(own,state);await own.context.OTPandaSession.ready;assert.equal(lease(own),undefined);
 const foreign=env({hash:'#auth=restart&state='+state,saved:rec});hold(foreign,'other-tab');await foreign.context.OTPandaSession.ready;assert.equal(lease(foreign).owner,'other-tab');
 const unbound=env({hash:'#auth=restart&state='+'x'.repeat(43),saved:rec});hold(unbound,state);await unbound.context.OTPandaSession.ready;assert.equal(lease(unbound).owner,state);
});
test('an owner that keeps the lease past the wait bound is never overridden: no navigation, nothing cleared',async()=>{
 const e=await renewingEnv();e.context.location.assigned=undefined;e.context.localStorage.removeItem(LEASE);
 let clock=NOW;const p=e.context.OTPandaSession.start('restore'),stop=Date.now()+8000;let settled=false;p.then(()=>{settled=true;});
 while(!settled&&Date.now()<stop){clock+=25000;e.setClock(clock);hold(e);await sleep(100);}
 assert.ok(settled,'wait is bounded');assert.equal(e.context.location.assigned,undefined);assert.equal(lease(e).owner,'other-tab');
});
test('unreadable or non-persisting shared storage refuses uncoordinated restore navigation',async()=>{
 for(const mode of ['throws','silent']){
  const e=env();await e.context.OTPandaSession.ready;const real=e.context.localStorage;
  e.context.localStorage=mode==='throws'?{getItem(){throw Error('denied');},setItem(){throw Error('denied');},removeItem(){throw Error('denied');}}:{getItem:k=>real.getItem(k),setItem(){},removeItem:k=>real.removeItem(k)};
  await e.context.OTPandaSession.start('restore');assert.equal(e.context.location.assigned,undefined,mode);assert.equal(e.context.OTPandaSession.status(),'session-paused',mode);
 }
});
test('a stale lease left by an earlier attempt of the same tab does not block its next attempt',async()=>{
 const e=env();await e.context.OTPandaSession.ready;await e.context.OTPandaSession.start('restore');const first=lease(e).owner;
 const t=Date.now();await e.context.OTPandaSession.start('restore');assert.ok(Date.now()-t<400);assert.notEqual(lease(e).owner,first);
});
test('only a fully validated matching return releases the lease: malformed, duplicate, unknown, bad notice or bad route cannot',async()=>{
 const good={state,verifier:'v'.repeat(43),created:NOW,restoreRetried:true};
 const cases=[['#auth=bogus&state='+state,good],['#auth=restart&auth=retry&state='+state,good],['#auth=restart&extra=1&state='+state,good],['#code=bad&state='+state,good],['#code='+token+'&extra=1&state='+state,good],['#auth=restart&state='+state,{...good,linkNotice:'bogus'}],['#auth=restart&state='+state,{...good,route:'../x'}],['#auth=restart&state='+state,{...good,created:NOW+5000}],['#auth=restart&state='+'y'.repeat(43),good],['#code='+token+'&state='+'y'.repeat(43),good]];
 for(const [hash,saved] of cases){const e=env({hash,saved:JSON.stringify(saved),seedLease:state});await e.context.OTPandaSession.ready;assert.equal(lease(e)?.owner,state,hash+JSON.stringify(saved).slice(0,60));}
 for(const hash of ['#auth=restart&state='+state,'#code='+token+'&state='+state]){const ok=env({hash,saved:JSON.stringify(good),seedLease:state});await ok.context.OTPandaSession.ready;assert.equal(lease(ok),undefined,hash);}
 const foreign=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify(good),seedLease:'other-tab'});await foreign.context.OTPandaSession.ready;assert.equal(lease(foreign).owner,'other-tab');
});
test('clear, logout-style clear and a superseding start release only this tab leases',async()=>{
 const e=env();await e.context.OTPandaSession.ready;await e.context.OTPandaSession.start('restore');assert.ok(lease(e));
 e.context.OTPandaSession.clear();assert.equal(lease(e),undefined);
 await e.context.OTPandaSession.start('restore');const first=lease(e).owner;await e.context.OTPandaSession.start('restore');assert.notEqual(lease(e).owner,first);
 e.context.localStorage.setItem(LEASE,JSON.stringify({owner:'other-tab',until:e.context.Date.now()+15000}));e.context.OTPandaSession.clear();assert.equal(lease(e).owner,'other-tab');
});
test('storage or navigation exceptions after taking the lease release it; a foreign lease is never touched',async()=>{
 for(const fail of ['session','assign']){
  const e=env();await e.context.OTPandaSession.ready;
  if(fail==='session'){const real=e.context.sessionStorage.setItem;e.context.sessionStorage.setItem=()=>{throw Error('quota');};}else e.context.location.assign=()=>{throw Error('blocked');};
  await assert.rejects(e.context.OTPandaSession.start('restore'),fail);assert.equal(lease(e),undefined,fail);
 }
 const f=env();await f.context.OTPandaSession.ready;f.context.sessionStorage.setItem=()=>{throw Error('quota');};f.context.localStorage.setItem(LEASE,JSON.stringify({owner:'other-tab',until:f.context.Date.now()+500}));
 f.context.Date.now=()=>NOW+600;await assert.rejects(f.context.OTPandaSession.start('restore'));assert.equal(lease(f),undefined);
});
test('every restore GET carries restore_v=1: startup, explicit, automatic retry, notice restore and signed renewal fallback',async()=>{
 const v=e=>new URL(e.context.location.assigned).searchParams.get('restore_v');
 const a=env({hint:true});await a.context.OTPandaSession.ready;assert.equal(v(a),'1','startup');
 const b=env();await b.context.OTPandaSession.ready;await b.context.OTPandaSession.start('restore');assert.equal(v(b),'1','explicit');
 const c=env({hint:true,hash:'#auth=retry&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await c.context.OTPandaSession.ready;assert.equal(v(c),'1','retry');
 const {e:d}=linkEnv('#auth=restart&state=');await d.context.OTPandaSession.ready;assert.equal(v(d),'1','notice');
 const r=await renewingEnv();r.setClock(NOW+250000);await r.context.OTPandaSession.maintain();r.setClock(NOW+300000);await r.context.OTPandaSession.maintain();refuseRenew(r);await r.context.OTPandaSession.read('/v1/manage/entries');await r.context.OTPandaSession.read('/v1/manage/entries');assert.equal(v(r),'1','renewal fallback');
 const g=env();await g.context.OTPandaSession.ready;await g.context.OTPandaSession.start('login');assert.equal(new URL(g.context.location.assigned).searchParams.has('restore_v'),false,'login carries no marker');
});
test('fresh sign-in or account switch epoch still clears another browser session even with hint present',async()=>{
 const {events:h,s}=await revokedEnv();assert.equal(s.status(),'restored');h.storage({key:'otpanda-phone-epoch-v1',newValue:'zzz'});assert.equal(s.status(),'sign-in-required');assert.equal(s.access(),undefined);
});
test('same-session restore does not publish a fresh-login epoch, while ordinary login still does',async()=>{
 for(const restore of [true,false]){const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,...(restore?{restore:true}:{})})});await e.context.OTPandaSession.ready;assert.equal(e.context.OTPandaSession.status(),'restored');assert.equal(Boolean(e.context.localStorage.getItem('otpanda-phone-epoch-v1')),!restore);}
});

test('a missing lease readback retries once; repeated non-persistence fails closed with visible pause',async()=>{
 for(const misses of [1,100]){
  const e=env();await e.context.OTPandaSession.ready;const st=e.context.localStorage,realSet=st.setItem.bind(st),realGet=st.getItem.bind(st);let writes=0;
  st.setItem=(k,v)=>{if(k==='otpanda.restore.lease.v1')writes++;realSet(k,v);};
  st.getItem=k=>k==='otpanda.restore.lease.v1'&&writes>0&&writes<=misses?undefined:realGet(k);
  await e.context.OTPandaSession.start('restore');
  if(misses===1){assert.equal(writes,2);assert.ok(e.context.location.assigned.includes('/auth/restore?'));}
  else {assert.equal(writes,3);assert.equal(e.context.location.assigned,undefined);assert.equal(e.context.OTPandaSession.status(),'session-paused');}
 }
});

test('client second factor: requester shows the server number only, never a pendingId slice; number clears on clear()',async()=>{
 const p={token,pendingId:'match-request',expiresAt:NOW+600000},e=flowEnv('protection',p);await e.context.OTPandaSession.ready;
 assert.equal(e.context.OTPandaSession.pendingLabel(),'','no number before the server provides one, and never a pendingId prefix');
 e.context.setTimeout=()=>1;e.context.clearTimeout=()=>{};
 e.context.fetch=async()=>({ok:true,status:200,text:async()=>JSON.stringify({status:'waiting',number:'47'})});
 const seen=[];e.context.OTPandaSession.protectionWatch(r=>seen.push(r));await new Promise(r=>setImmediate(r));
 assert.equal(e.context.OTPandaSession.pendingLabel(),'47');assert.deepEqual(seen,['changed']);
 e.context.OTPandaSession.clear();assert.equal(e.context.OTPandaSession.pendingLabel(),'');
 const f=flowEnv('protection',p);await f.context.OTPandaSession.ready;f.context.setTimeout=()=>1;f.context.clearTimeout=()=>{};
 f.context.fetch=async()=>({ok:true,status:200,text:async()=>JSON.stringify({status:'waiting',number:'<b>9</b>'})});
 f.context.OTPandaSession.protectionWatch(()=>{});await new Promise(r=>setImmediate(r));assert.equal(f.context.OTPandaSession.pendingLabel(),'','malformed number is ignored');
});
test('client second factor: clientApproval status/approve/deny use bearer, no cookies, exact bodies; wrong number maps to denied',async()=>{
 const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW})});await e.context.OTPandaSession.ready;
 const calls=[];let mode='ok';e.context.fetch=async(url,o)=>{calls.push({url,o});assert.equal(o.credentials,'omit');assert.equal(o.headers.Authorization,'Bearer '+token);
  if(url.endsWith('/status'))return{ok:true,status:200,text:async()=>JSON.stringify({enabled:true,pending:[{pendingId:'p1',choices:['11','22','33'],expiresInMs:1000}],changes:[]})};
  if(mode==='wrong')return{ok:false,status:403,text:async()=>JSON.stringify({error:'wrong_number',status:'denied'})};
  if(mode==='restart')return{ok:false,status:403,text:async()=>JSON.stringify({error:'restart'})};
  return{ok:true,status:200,text:async()=>'{"status":"ok"}'};};
 const S=e.context.OTPandaSession,B='https://otpanda-api.abrahammurciano.workers.dev/v1/manage/security/';
 const st=JSON.parse(await S.clientApproval('status'));assert.equal(st.pending[0].choices.length,3);assert.equal(calls[0].url,B+'status');assert.equal(calls[0].o.method,'GET');
 assert.equal(await S.clientApproval('approve','p1','22'),'approved');assert.equal(calls[1].url,B+'approve');assert.equal(calls[1].o.body,JSON.stringify({pendingId:'p1',number:'22'}));
 assert.equal(await S.clientApproval('deny','p1'),'denied');assert.equal(calls[2].o.body,JSON.stringify({pendingId:'p1'}));
 mode='wrong';assert.equal(await S.clientApproval('approve','p1','11'),'denied');
 mode='restart';await assert.rejects(()=>S.clientApproval('approve','p1','11'));
 const n=calls.length;for(const bad of [['approve','p1','7'],['approve','p1','100'],['approve','','22'],['approve','p1',''],['nope','p1','22']])await assert.rejects(()=>S.clientApproval(...bad));assert.equal(calls.length,n,'invalid input never reaches the network');
});

test('requester wait socket: one ticket, one socket, no periodic polling while connected; hints read immediately; backoff only when disconnected',async()=>{
 const p={token,pendingId:'match-request',expiresAt:NOW+600000},e=flowEnv('protection',p);await e.context.OTPandaSession.ready;
 const timers=[];e.context.setTimeout=(f,ms)=>{timers.push({f,ms});return timers.length;};e.context.clearTimeout=()=>{};
 const sockets=[];e.context.WebSocket=function(url,protocols){this.url=url;this.protocols=protocols;this.closed=false;this.close=()=>{this.closed=true;};sockets.push(this);};
 const calls=[];let status={status:'waiting',number:'47'},ticketMode='ok',inflight;
 const T='pw1.'+'A'.repeat(16)+'.'+'B'.repeat(43);
 e.context.fetch=async(url,o)=>{
  calls.push(url.replace('https://otpanda-api.abrahammurciano.workers.dev',''));assert.equal(o.credentials,'omit');assert.equal(o.headers['X-OTPanda-Pending'],token);assert.equal(o.method,'POST');assert.equal(o.body,'{}');
  if(url.endsWith('/wait-ticket')){if(ticketMode==='403')return{ok:false,status:403,text:async()=>'{}'};if(ticketMode==='404')return{ok:false,status:404,text:async()=>'{}'};return{ok:true,status:200,text:async()=>JSON.stringify({ticket:T,expires_at:1,close_at:2,serverTime:3})};}
  assert.ok(url.endsWith('/status'));if(inflight)await inflight;const v=status;return{ok:true,status:200,text:async()=>JSON.stringify(v)};};
 const seen=[],stop=e.context.OTPandaSession.protectionWatch(r=>seen.push(r));
 for(let i=0;i<5;i++)await new Promise(r=>setImmediate(r));
 assert.equal(sockets.length,1);assert.equal(sockets[0].url,'wss://otpanda-api.abrahammurciano.workers.dev/auth/google/protection/wait');assert.deepEqual(Array.from(sockets[0].protocols),['otpanda.v1',T]);
 assert.equal(timers.filter(t=>t.ms<600000).length,0,'no 30 s poll timer exists while the socket is up');
 const reads=()=>calls.filter(c=>c.endsWith('/status')).length,r0=reads();
 sockets[0].onopen();await new Promise(r=>setImmediate(r));assert.equal(reads(),r0+1,'open re-reads status');
 assert.equal(e.context.OTPandaSession.pendingLabel(),'47');
 sockets[0].onmessage({data:'garbage'});await new Promise(r=>setImmediate(r));assert.equal(reads(),r0+1,'only the exact hint reads');
 status={status:'approved'};sockets[0].onmessage({data:'{"v":1,"t":"changed"}'});await new Promise(r=>setImmediate(r));await new Promise(r=>setImmediate(r));
 assert.equal(reads(),r0+2,'a hint reads at once (no 10 s coalescing)');assert.ok(seen.includes('changed'));
 stop();assert.equal(sockets[0].closed,true,'stop closes the socket');
 // a hint during an in-flight read is not lost
 const f=flowEnv('protection',p);await f.context.OTPandaSession.ready;const ft=[];f.context.setTimeout=(fn,ms)=>{ft.push({fn,ms});return ft.length;};f.context.clearTimeout=()=>{};
 const fs=[];f.context.WebSocket=function(){this.close=()=>{};fs.push(this);};let n=0,release;
 f.context.fetch=async url=>{if(url.endsWith('/wait-ticket'))return{ok:true,status:200,text:async()=>JSON.stringify({ticket:T})};n++;const mine=n;if(mine===2){await new Promise(r=>release=r);}return{ok:true,status:200,text:async()=>JSON.stringify({status:'waiting'})};};
 f.context.OTPandaSession.protectionWatch(()=>{});for(let i=0;i<5;i++)await new Promise(r=>setImmediate(r));
 fs[0].onopen();await new Promise(r=>setImmediate(r));assert.equal(n,2,'open read in flight');
 fs[0].onmessage({data:'{"v":1,"t":"changed"}'});release();for(let i=0;i<6;i++)await new Promise(r=>setImmediate(r));assert.equal(n,3,'the hint that arrived mid-read caused one more read');
});
test('requester wait socket: close reads status then reconnects on a 1 s doubling jittered backoff capped at 30 s; ticket 403 ends; ticket 404 keeps only backoff reads',async()=>{
 const p={token,pendingId:'match-request',expiresAt:NOW+600000},e=flowEnv('protection',p);await e.context.OTPandaSession.ready;
 const timers=[];e.context.setTimeout=(f,ms)=>{timers.push({f,ms});return timers.length;};e.context.clearTimeout=()=>{};
 const sockets=[];e.context.WebSocket=function(){this.close=()=>{};sockets.push(this);};
 const T='pw1.'+'A'.repeat(16)+'.'+'B'.repeat(43);let ticket='ok',reads=0,tickets=0;
 e.context.fetch=async url=>{if(url.endsWith('/wait-ticket')){tickets++;return ticket==='ok'?{ok:true,status:200,text:async()=>JSON.stringify({ticket:T})}:{ok:false,status:ticket==='404'?404:403,text:async()=>'{}'};}reads++;return{ok:true,status:200,text:async()=>JSON.stringify({status:'waiting'})};};
 const closed=[];e.context.OTPandaSession.protectionWatch(r=>closed.push(r));for(let i=0;i<5;i++)await new Promise(r=>setImmediate(r));
 const last=()=>timers.filter(t=>t.ms<600000).at(-1);
 const tick=async()=>{for(let i=0;i<6;i++)await new Promise(r=>setImmediate(r));};
 // quick close after open (<10 s) counts as a failure: delays climb 1,2,4,8,16,30,30
 const want=[1000,2000,4000,8000,16000,30000,30000];
 for(const w of want){const s=sockets.at(-1);s.onopen();await tick();timers.length=0;s.onclose();await tick();const t=last();assert.ok(t.ms>=Math.round(w*0.8)-1&&t.ms<=Math.round(w*1.2)+1,w+' got '+t.ms);const before=sockets.length;t.f();await tick();assert.equal(sockets.length,before+1);}
 assert.ok(reads>=want.length*2,'each close reads status once; each open reads once');
 ticket='404';const s=sockets.at(-1);timers.length=0;s.onclose();await tick();const r1=reads,t1=tickets;last().f();await tick();assert.equal(tickets,t1+1);assert.ok(reads>r1,'a failed attempt reads status once');assert.ok(last().ms>=24000-1,'backoff stays capped, no 30 s poll plus reconnect storm');
 ticket='403';const r2=reads;last().f();await tick();assert.deepEqual(closed.filter(x=>x==='closed'),[],'ticket 403 alone is not terminal');assert.ok(reads>r2,'ticket 403 forces one status read');
});
test('requester wait socket: ticket 403 while still waiting bumps failure and schedules a reconnect (no silent wait)',async()=>{
 const p={token,pendingId:'match-request',expiresAt:NOW+600000},e=flowEnv('protection',p);await e.context.OTPandaSession.ready;
 const timers=[];e.context.setTimeout=(f,ms)=>{timers.push({f,ms});return timers.length;};e.context.clearTimeout=()=>{};
 e.context.WebSocket=function(){this.close=()=>{};};let tickets=0,reads=0;
 e.context.fetch=async url=>{if(url.endsWith('/wait-ticket')){tickets++;return{ok:false,status:403,text:async()=>'{}'};}reads++;return{ok:true,status:200,text:async()=>JSON.stringify({status:'waiting'})};};
 const got=[];e.context.OTPandaSession.protectionWatch(r=>got.push(r));for(let i=0;i<8;i++)await new Promise(r=>setImmediate(r));
 assert.ok(!got.includes('closed'));assert.equal(tickets,1);
 const rt=timers.filter(t=>t.ms<600000&&t.ms<=40000);assert.ok(rt.length>=1,'a reconnect timer is armed');
 const before=tickets;rt.at(-1).f();for(let i=0;i<8;i++)await new Promise(r=>setImmediate(r));assert.equal(tickets,before+1,'the reconnect retries the ticket');
});
test('requester wait socket: ticket 403 racing an approval reads status, sees approved and completes; a terminal status 403 ends',async()=>{
 const p={token,pendingId:'match-request',expiresAt:NOW+600000},e=flowEnv('protection',p);await e.context.OTPandaSession.ready;
 e.context.setTimeout=()=>1;e.context.clearTimeout=()=>{};e.context.WebSocket=function(){this.close=()=>{};};
 let st='approved';
 e.context.fetch=async url=>{if(url.endsWith('/wait-ticket'))return{ok:false,status:403,text:async()=>'{}'};return st==='terminal'?{ok:false,status:403,text:async()=>'{}'}:{ok:true,status:200,text:async()=>JSON.stringify({status:st})};};
 const got=[];e.context.OTPandaSession.protectionWatch(r=>got.push(r));for(let i=0;i<8;i++)await new Promise(r=>setImmediate(r));
 assert.ok(got.includes('changed'),'approved was surfaced so the screen completes');assert.ok(!got.includes('closed'));
 const f=flowEnv('protection',{token,pendingId:'match-request',expiresAt:NOW+600000});await f.context.OTPandaSession.ready;f.context.setTimeout=()=>1;f.context.clearTimeout=()=>{};f.context.WebSocket=function(){this.close=()=>{};};
 st='terminal';f.context.fetch=async url=>url.endsWith('/wait-ticket')?{ok:false,status:403,text:async()=>'{}'}:{ok:false,status:403,text:async()=>'{}'};
 const g=[];f.context.OTPandaSession.protectionWatch(r=>g.push(r));for(let i=0;i<8;i++)await new Promise(r=>setImmediate(r));
 assert.deepEqual(g.filter(x=>x==='closed'),['closed']);
});
test('a recycled page finishes a toggle whose passkey already succeeded',async()=>{
  const saved=JSON.stringify({state,verifier:'v'.repeat(43),created:NOW});
  const shared=new Map();
  const e=env({hash:'#code='+token+'&state='+state,saved,sessionValues:shared});
  await e.context.OTPandaSession.ready;
  e.context.navigator={credentials:{get:async()=>credential()}};
  e.context.fetch=async(url,o)=>{const step=url.split('/').at(-1);
    if(step==='begin')return{ok:true,text:async()=>JSON.stringify({token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',userVerification:'required',challenge:'A'.repeat(43),allowCredentials:[]}})};
    if(step==='finish')return new Promise(()=>{});
    return{ok:true,text:async()=>'{}'};};
  const p=e.context.OTPandaSession.security('toggle',true);
  p.catch(()=>{});
  for(let i=0;i<500&&!shared.has('otpanda.security.toggle.v1');i++)await new Promise(r=>setImmediate(r));
  assert.ok(shared.has('otpanda.security.toggle.v1'),'finish body was stashed before the answer');
  // A recycled tab restores through the first-party restore round trip.
  const e2=env({hint:true,sessionValues:shared});
  await e2.context.OTPandaSession.ready;
  assert.match(e2.context.location.assigned,/^https:\/\/otpanda-api.*\/auth\/restore\?/);
  const restore=JSON.parse(e2.stored);
  const e3=env({hash:'#code='+token+'&state='+restore.state,saved:e2.stored,sessionValues:shared});
  await e3.context.OTPandaSession.ready;
  assert.equal(e3.context.OTPandaSession.status(),'restored');
  const steps=[];
  e3.context.fetch=async(url,o)=>{const step=url.split('/').at(-1);steps.push(step);
    if(step==='finish'){assert.equal(JSON.parse(o.body).token,token);assert.equal(JSON.parse(o.body).enabled,true);return{ok:true,text:async()=>'{}'};}
    return{ok:true,text:async()=>JSON.stringify({enabled:true,pending:[],changes:[]})};};
  await e3.context.OTPandaSession.security('status');
  assert.deepEqual(steps,['finish','status']);
  assert.ok(!shared.has('otpanda.security.toggle.v1'));
});
const toggleStash=(created=NOW)=>JSON.stringify({created,body:{enabled:true,warningAccepted:true,token,response:{id:'AQID'}}});
async function restoredEnv(shared){const e=env({hash:'#code='+token+'&state='+state,saved:JSON.stringify({state,verifier:'v'.repeat(43),created:NOW}),sessionValues:shared});await e.context.OTPandaSession.ready;return e;}
test('a refused toggle finish is final and never replays',async()=>{
  const shared=new Map();
  const e=await restoredEnv(shared);
  e.context.navigator={credentials:{get:async()=>credential()}};
  e.context.fetch=async(url,o)=>{const step=url.split('/').at(-1);
    if(step==='begin')return{ok:true,status:200,text:async()=>JSON.stringify({token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',userVerification:'required',challenge:'A'.repeat(43),allowCredentials:[]}})};
    if(step==='finish')return{ok:false,status:403,text:async()=>'{}'};
    return{ok:true,status:200,text:async()=>JSON.stringify({enabled:false,pending:[],changes:[]})};};
  await assert.rejects(e.context.OTPandaSession.security('toggle',true));
  assert.ok(!shared.has('otpanda.security.toggle.v1'),'refused finish dropped the stash');
  const steps=[];
  e.context.fetch=async(url,o)=>{steps.push(url.split('/').at(-1));return{ok:true,status:200,text:async()=>JSON.stringify({enabled:false,pending:[],changes:[]})};};
  await e.context.OTPandaSession.security('status');
  await e.context.OTPandaSession.security('status');
  assert.deepEqual(steps,['status','status']);
});
test('sign-out clears a stashed toggle finish; a new sign-in never replays it',async()=>{
  const shared=new Map();
  const e=await restoredEnv(shared);
  e.context.navigator={credentials:{get:async()=>credential()}};
  e.context.fetch=async(url,o)=>{const step=url.split('/').at(-1);
    if(step==='begin')return{ok:true,status:200,text:async()=>JSON.stringify({token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',userVerification:'required',challenge:'A'.repeat(43),allowCredentials:[]}})};
    if(step==='finish')return new Promise(()=>{});
    return{ok:true,status:200,text:async()=>'{}'};};
  const p=e.context.OTPandaSession.security('toggle',true);
  p.catch(()=>{});
  for(let i=0;i<500&&!shared.has('otpanda.security.toggle.v1');i++)await new Promise(r=>setImmediate(r));
  assert.ok(shared.has('otpanda.security.toggle.v1'));
  e.context.OTPandaSession.clear();
  assert.ok(!shared.has('otpanda.security.toggle.v1'),'sign-out cleared the stash');
  const e2=await restoredEnv(shared);
  const steps=[];
  e2.context.fetch=async(url,o)=>{steps.push(url.split('/').at(-1));return{ok:true,status:200,text:async()=>JSON.stringify({enabled:false,pending:[],changes:[]})};};
  await e2.context.OTPandaSession.security('status');
  assert.deepEqual(steps,['status']);
});
test('a malformed or expired toggle stash is dropped without a finish',async()=>{
  for(const bad of ['not json','{"junk":1}',JSON.stringify({created:NOW-121000,body:{enabled:true,warningAccepted:true,token,response:{id:'AQID'}}}),JSON.stringify({created:NOW,body:{enabled:'yes'}})]){
    const shared=new Map([['otpanda.security.toggle.v1',bad]]);
    const e=await restoredEnv(shared);
    const steps=[];
    e.context.fetch=async(url,o)=>{steps.push(url.split('/').at(-1));return{ok:true,status:200,text:async()=>JSON.stringify({enabled:false,pending:[],changes:[]})};};
    await e.context.OTPandaSession.security('status');
    assert.deepEqual(steps,['status']);
    assert.ok(!shared.has('otpanda.security.toggle.v1'),'bad stash removed');
  }
});
test('concurrent status reads replay a stashed toggle finish once',async()=>{
  const shared=new Map([['otpanda.security.toggle.v1',toggleStash()]]);
  const e=await restoredEnv(shared);
  const steps=[];
  e.context.fetch=async(url,o)=>{const step=url.split('/').at(-1);steps.push(step);return{ok:true,status:200,text:async()=>step==='finish'?'{}':JSON.stringify({enabled:true,pending:[],changes:[]})};};
  await Promise.all([e.context.OTPandaSession.security('status'),e.context.OTPandaSession.security('status')]);
  assert.deepEqual(steps.filter(s=>s==='finish').length,1);
  assert.ok(!shared.has('otpanda.security.toggle.v1'));
  await e.context.OTPandaSession.security('status');
  assert.deepEqual(steps.filter(s=>s==='finish').length,1);
});
async function refusedFinishEnv(shared,finishResponse){
  const e=await restoredEnv(shared);
  e.context.navigator={credentials:{get:async()=>credential()}};
  e.context.fetch=async(url)=>{const step=url.split('/').at(-1);
    if(step==='begin')return{ok:true,status:200,text:async()=>JSON.stringify({token,expiresAt:NOW+120000,options:{rpId:'otpanda.github.io',userVerification:'required',challenge:'A'.repeat(43),allowCredentials:[]}})};
    return finishResponse;};
  return e;
}
test('5xx and 401 on finish keep the stash; non-JSON 403 drops it',async()=>{
  for(const [status,keeps] of [[500,true],[401,true],[429,true],[403,false],[409,false]]){
    const shared=new Map();
    const e=await refusedFinishEnv(shared,{ok:false,status,text:async()=>'<html>nope</html>'});
    await assert.rejects(e.context.OTPandaSession.security('toggle',true));
    assert.equal(shared.has('otpanda.security.toggle.v1'),keeps,'status '+status);
  }
});

// Refs #444: a reopened invite link must land on the invite page, whose copy
// explains the link is no longer held or already used, never on the bare code
// list. The first open strips the token from the URL, so a reload or revisit
// of that entry arrives as '#/invite' with no token and no stashed
// continuation; the route must still survive the silent session restore.
test('stripped invite route survives the silent restore as a continuation',async()=>{
 const first=env({sharing:true,hash:'#/invite',hint:true});await first.context.OTPandaSession.ready;
 const p=JSON.parse(first.stored);assert.equal(p.inviteContinuation,true);assert.equal(p.inviteAuto,undefined);
 const second=env({sharing:true,hash:'#code='+token+'&state='+p.state,saved:first.stored});await second.context.OTPandaSession.ready;
 assert.equal(second.context.OTPandaSession.status(),'restored');
 assert.equal(second.context.OTPandaNavigation.current(),'invite');
 assert.equal(second.context.OTPandaSession.invitePending(),false);
 assert.equal(second.context.location.hash,'#/invite');
});
test('invite continuation without a stashed token still lands on the invite page',async()=>{
 const saved=JSON.stringify({state,verifier:'v'.repeat(43),created:NOW,restore:true,inviteContinuation:true});
 const e=env({sharing:true,hash:'#code='+token+'&state='+state,saved});await e.context.OTPandaSession.ready;
 assert.equal(e.context.OTPandaSession.status(),'restored');
 assert.equal(e.context.OTPandaNavigation.current(),'invite');
 assert.equal(e.context.OTPandaSession.invitePending(),false);
 assert.equal(e.context.location.hash,'#/invite');
});
test('signed-in reopen restores onto the invite page with the token pending and no auto-accept',async()=>{
 const secret='R'.repeat(43),storage=new Map(),first=env({sharing:true,hash:'#/invite/'+secret,hint:true,sessionValues:storage});
 await first.context.OTPandaSession.ready;const p=JSON.parse(first.stored);assert.equal(p.inviteContinuation,true);assert.ok(!first.stored.includes(secret));
 const second=env({sharing:true,hash:'#code='+token+'&state='+p.state,saved:first.stored,sessionValues:storage});await second.context.OTPandaSession.ready;
 assert.equal(second.context.OTPandaNavigation.current(),'invite');
 assert.equal(second.context.OTPandaSession.invitePending(),true);
 assert.equal(second.context.OTPandaSession.inviteAutoAccept(),false);
 assert.equal(second.context.location.hash,'#/invite');
});
