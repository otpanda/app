// Joined lock acceptance bridge: hosts the REAL API20 auth-only worker (exact
// released main58e9 lineage) over loopback HTTP with a REAL local workerd D1,
// all migrations applied. Bootstrap uses the real services: owner signup with a
// REAL WebAuthn passkey ceremony (fixture authenticator, real ECDSA), a real
// web device session, and a real native (android) device session through the
// REAL NativeSessionService mint+exchange with a real P-256 renewal key.
//
// Harness roles (loopback only, /harness/*, never reach the worker):
// - /harness/sign plays the Android Keystore: real ECDSA DER signature over the
//   exact message bytes the Dart client built (server verifies the raw form).
// - /harness/assert plays the synthetic Credential Manager provider: a REAL
//   WebAuthn assertion from the fixture authenticator (real crypto; explicitly
//   NOT a Google/Samsung provider).
// Environment: LOCK_API_SRC (path to the API20 tree), default /tmp/api-pc.
// Prints one JSON state line on stdout, then serves until killed.
import {createServer} from 'node:http';
import {readFileSync,readdirSync} from 'node:fs';
import {join} from 'node:path';
import {getPlatformProxy} from 'wrangler';
const SRC=process.env.LOCK_API_SRC??'/tmp/api-pc';
const {createAuthOnlyWorker}=await import(join(SRC,'src/auth-only-worker.js'));
const {AccountIdentityService}=await import(join(SRC,'src/account-identity.js'));
const {PasskeySignupService}=await import(join(SRC,'src/passkey-signup.js'));
const {DeviceSessionService}=await import(join(SRC,'src/device-sessions.js'));
const {NativeSessionService,NATIVE_REDIRECT}=await import(join(SRC,'src/native-sessions.js'));
const {pkceChallenge}=await import(join(SRC,'src/browser-exchanges.js'));
const {authenticator}=await import(join(SRC,'test/passkey-fixture.js'));
const API='https://otpanda-api.abrahammurciano.workers.dev';
const b64u=b=>Buffer.from(b).toString('base64url');
const proxy=await getPlatformProxy({configPath:join(SRC,'test/wrangler-test.json'),persist:{path:'/tmp/lockjoin-d1/.state-'+process.pid+'-'+Date.now()}});
const db=proxy.env.DB;
for(const file of readdirSync(join(SRC,'migrations')).sort()){
 const lines=readFileSync(join(SRC,'migrations',file),'utf8').split('\n').map(l=>l.replace(/\s--.*$/,'')).filter(l=>!/^\s*$/.test(l)&&!/\bPRAGMA\b/i.test(l)&&!l.trim().startsWith('--'));
 const statements=[];let current='',triggerMode=false;
 for(const line of lines){
  const trimmed=line.trim();
  if(!current&&/CREATE\s+TRIGGER/i.test(trimmed))triggerMode=true;
  current+=(current?' ':'')+trimmed;
  if(triggerMode){if(/^END\s*;\s*$/.test(trimmed)){statements.push(current);current='';triggerMode=false;}}
  else if(/;\s*$/.test(trimmed)){statements.push(current);current='';}
 }
 if(current.trim())statements.push(current);
 for(const statement of statements)await db.exec(statement);
}
// Real owner signup: real email challenge, real passkey registration ceremony.
const identity=new AccountIdentityService(db),signup=new PasskeySignupService(db),pass=authenticator();
const c0=await identity.issueEmailChallenge({purpose:'signup-email',email:'joined@example.com'});
const c1=await signup.begin({email:'joined@example.com',emailToken:c0.token,binding:'rt-joined@example.com'});
const proof=await signup.finish({token:c1.token,binding:'rt-joined@example.com',response:pass.registration({expected:c1.options.challenge})});
const sessions=new DeviceSessionService(db);
const web=await sessions.issue({proof:{...proof,purpose:'authenticate',verifiedAt:Date.now()},clientKind:'web'});
// Real native session through the real mint+exchange with a real renewal key.
const deviceKey=await crypto.subtle.generateKey({name:'ECDSA',namedCurve:'P-256'},true,['sign','verify']);
const raw=new Uint8Array(await crypto.subtle.exportKey('raw',deviceKey.publicKey));
const renewalKey=b64u(raw); // 0x04||X||Y, the exact form Dart encodeRenewalKey produces
const native=new NativeSessionService(db,{});
const verifier='v'.repeat(64);
const minted=await native.mint({sourceDeviceId:web.deviceId,challenge:await pkceChallenge(verifier),redirectUri:NATIVE_REDIRECT});
if(!minted)throw new Error('native mint refused');
const exchanged=await native.exchange({code:minted.code,verifier,redirectUri:NATIVE_REDIRECT,renewalKey});
if(!exchanged?.access)throw new Error('native exchange refused');
const keyObject=await crypto.subtle.exportKey('jwk',deviceKey.privateKey);
const {createPrivateKey,sign}=await import('node:crypto');
const nodeKey=createPrivateKey({key:keyObject,format:'jwk'});
const worker=createAuthOnlyWorker(),yes={limit:async()=>({success:true})};
const key=await crypto.subtle.exportKey('raw',await crypto.subtle.generateKey({name:'AES-GCM',length:256},true,['encrypt','decrypt']));
const env={DEPLOYMENT_STAGE:'auth-only',DB:db,ACTIVE_KEY_ID:'v1',ENCRYPTION_KEYRING:JSON.stringify([{id:'v1',key:Buffer.from(key).toString('base64url')}]),IDENTITY_ADDRESS_LIMIT:yes,IDENTITY_AUTH_GLOBAL_LIMIT:yes,IDENTITY_READ_GLOBAL_LIMIT:yes};
const readBody=async req=>{const chunks=[];for await(const c of req)chunks.push(c);return Buffer.concat(chunks);};
const jsonOut=(res,status,obj)=>{res.writeHead(status,{'content-type':'application/json'});res.end(JSON.stringify(obj));};
let assertionCounter=0;
const server=createServer(async(req,res)=>{
 try{
  const url=new URL(req.url,'http://127.0.0.1');
  if(url.pathname==='/harness/state')return jsonOut(res,200,{deviceId:exchanged.deviceId,access:exchanged.access,accessExpiresAt:exchanged.accessExpiresAt});
  if(url.pathname==='/harness/sign'){
   const {message}=JSON.parse((await readBody(req)).toString());
   const der=sign('sha256',Buffer.from(message,'base64url'),nodeKey); // DER, like Android Keystore
   return jsonOut(res,200,{der:b64u(der)});
  }
  if(url.pathname==='/harness/assert'){
   const {options}=JSON.parse((await readBody(req)).toString());
   assertionCounter+=1;
   return jsonOut(res,200,{response:pass.assertion({expected:options.challenge,counter:assertionCounter})});
  }
  // Everything else: the REAL worker, built with the real API origin and cf.
  const body=await readBody(req);
  const headers={'CF-Connecting-IP':'192.0.2.1'};
  for(const h of ['content-type','authorization'])if(req.headers[h])headers[h]=req.headers[h];
  const request=new Request(API+url.pathname,{method:req.method,headers,body:body.length?body:undefined});
  Object.defineProperty(request,'cf',{value:{colo:'LHR',httpProtocol:'HTTP/2',tlsVersion:'TLSv1.3'}});
  const response=await worker.fetch(request,env);
  const out=Buffer.from(await response.arrayBuffer());
  const h={'content-type':response.headers.get('content-type')??'application/json'};
  res.writeHead(response.status,h);res.end(out);
 }catch(e){jsonOut(res,500,{error:'bridge',detail:String(e&&e.message||e)});}
});
await new Promise(r=>server.listen(0,'127.0.0.1',r));
console.log(JSON.stringify({port:server.address().port,deviceId:exchanged.deviceId,ownerId:web.ownerId,access:exchanged.access,accessExpiresAt:exchanged.accessExpiresAt}));
