/* Runs before Flutter or any other app script. Access stays in this closure. */
(() => {
  'use strict';
  // Challenge lifetime is 120 s. A device clock up to 300 s behind the server sees the
  // expiry that much further ahead; a clock ahead only sees less time left. Beyond
  // that, fail closed. The WebAuthn prompt timeout stays capped at 120 s.
  const CHALLENGE_MAX_AHEAD = 120000 + 300000;
  const API = 'https://otpanda-api.abrahammurciano.workers.dev';
  const REDIRECT = 'https://otpanda.github.io/app/';
  // The self-declared platform report every session-creating start carries (display only, never authority).
  // Anything odd while reading the user agent means no report: a report must never break a sign-in.
  const platformReport = () => {
    try {
      const ua = navigator.userAgent ?? '';
      const browser = /Edg\//.test(ua) ? 'edge' : /OPR\//.test(ua) ? 'opera' : /SamsungBrowser\//.test(ua) ? 'samsung' : /Chrome\//.test(ua) ? 'chrome' : /Firefox\//.test(ua) ? 'firefox' : /Safari\//.test(ua) ? 'safari' : 'other';
      const os = /Windows/.test(ua) ? 'windows' : /Android/.test(ua) ? 'android' : /iPhone|iPad|iPod/.test(ua) ? 'ios' : /CrOS/.test(ua) ? 'chromeos' : /Mac OS X|Macintosh/.test(ua) ? 'mac' : /Linux/.test(ua) ? 'linux' : 'other';
      return { browser, os, name: null };
    } catch { return undefined; }
  };
  // The per-area versions read (app#725): the four area names, each a small
  // non-negative integer, in any order, and nothing else. A path that is not
  // exactly that is refused here, before the network.
  const validVersionsPath = path => {
    if (typeof path !== 'string' || !path.startsWith('/v1/manage/versions?')) return false;
    const parts = path.slice('/v1/manage/versions?'.length).split('&');
    if (parts.length !== 4) return false;
    const seen = new Set();
    for (const part of parts) {
      const m = /^(entries|organization|sources|account)=(\d{1,10})$/.exec(part);
      if (!m || seen.has(m[1])) return false;
      seen.add(m[1]);
    }
    return seen.size === 4;
  };
  const GMAIL_SCOPES = ['https://www.googleapis.com/auth/gmail.readonly', 'https://www.googleapis.com/auth/gmail.labels', 'https://www.googleapis.com/auth/gmail.settings.basic'];
  const sameScopes = v => { if (typeof v !== 'string') return false; const p = v.split(' '); return p.length === GMAIL_SCOPES.length && new Set(p).size === p.length && GMAIL_SCOPES.every(x => p.includes(x)); };
  const KEY = 'otpanda.restore.tab.v1';
  // A started extra-verification toggle: persisted before the passkey prompt so a
  // recycled page can still finish a ceremony whose assertion already happened.
  // Never an authorization input; the finish POST alone changes the setting.
  const TOGGLE_KEY = 'otpanda.security.toggle.v1';
  const READ_RESTORE_KEY = 'otpanda.read.restore.v1';
  // Static identity (email, picture) cached for this sign-in only. It dies with the
  // session-present flag and is never read without matching owner and session ids.
  const PROFILE_KEY = 'otpanda-profile-v1';
  const forgetProfile=()=>{try{localStorage.removeItem(PROFILE_KEY);}catch{}};
  // Another tab ended or replaced the sign-in: this tab stops using and showing
  // the cached identity until it starts a sign-in itself.
  let profileRevoked=false;const revokeListeners=new Set();
  const revokeProfile=()=>{if(profileRevoked)return;profileRevoked=true;clearPhoneProfile();dropInvite();forgetProfile();for(const f of [...revokeListeners]){try{f();}catch{}}};
  try{globalThis.addEventListener?.('storage',e=>{if(e.key==='otpanda-phone-epoch-v1'){clear();status='sign-in-required';return;}if(e.key==='otpanda-session-present'&&e.newValue!=='yes'&&!phoneSession&&(access||restoring||status==='restoring')){clear();status='sign-in-required';}if(e.key===null||(e.key==='otpanda-session-present'&&e.newValue!=='yes')||(e.key===PROFILE_KEY&&e.newValue===null))revokeProfile();});}catch{}
  const resetReadRestore=()=>{try{sessionStorage.removeItem(READ_RESTORE_KEY);}catch{}};
  const VIEW_KEY = 'otpanda.view.tab.v1';
  // Signed-in "Connect Google": one tab-scoped marker holding only an opaque
  // state and the route to come back to. No token, key or bearer is stored.
  const LINK_KEY = 'otpanda.google-link.tab.v1';
  const LINK_NOTICES = ['connected', 'restart', 'mismatch', 'cancelled'];
  const validView = v => Number.isInteger(v) && v >= 0 && v <= 5;
  let view = 0;
  try { const stored=sessionStorage.getItem(VIEW_KEY);if(stored!==null&&/^[0-5]$/.test(stored))view=Number(stored); } catch {}
  const forgetView=()=>{view=0;try{sessionStorage.removeItem(VIEW_KEY);}catch{}};
  let phoneClaimFlight,phoneSession=false,memoryPhoneProfile,phoneActiveEpoch,phoneLoggingOut=false;
  const phoneEpoch=()=>{try{return localStorage.getItem('otpanda-phone-epoch-v1')??'';}catch{return '';}};
  const clearPhoneProfile=()=>{try{localStorage.setItem('otpanda-phone-epoch-v1',random());}catch{}const p=globalThis.OTPandaPhoneRequester?.create();if(p?.withSession)void p.withSession(c=>c.clear()).catch(()=>{});if(p?.complete)void p.complete().catch(()=>{});};
  let signingKey, renewal, renewing, restoring, serverOffset=0, renewalRetryAt=0;
  const serverNow=()=>Date.now()+serverOffset;
  let authPendingAction='',authFailure='',authFailureStage='invalid-return';
  let linkResult, access, expires = 0, status = 'idle', generation = 0, loginPending, entryEmail='',enrollment,googlePending,protectionPending,protectionDone,protectionFlight,protectionNumber='',toggleResume;
  // Tab-only invite secret. Capture before routing, pending callback handling or any await.
  let inviteToken,inviteBound,inviteIdentity,inviteAutomatic=false;
  const INVITE_KEY='otpanda.invite.tab.v1';
  const storedInvite=()=>{try{const v=JSON.parse(sessionStorage.getItem(INVITE_KEY));return v&&/^[A-Za-z0-9_-]{32,512}$/.test(v.token)&&Number.isSafeInteger(v.created)&&Date.now()>=v.created&&Date.now()-v.created<900000?v:null;}catch{return null;}};
  const stashInvite=t=>{try{sessionStorage.setItem(INVITE_KEY,JSON.stringify({token:t,created:Date.now()}));}catch{}};
  const sharingEnabled=true;
  const dropInvite=()=>{inviteToken=undefined;inviteBound=undefined;inviteIdentity=undefined;inviteAutomatic=false;try{sessionStorage.removeItem(INVITE_KEY);}catch{}};
  const captureInvite=()=>{
    if(!location.hash.startsWith('#/invite/'))return false;
    const m=/^#\/invite\/([A-Za-z0-9_-]{32,512})$/.exec(location.hash);
    history.replaceState(null,'',location.pathname+location.search+'#/invite');
    dropInvite();if(m){inviteToken=m[1];stashInvite(inviteToken);if(access)inviteBound=generation;}
    return true;
  };
  captureInvite();
  const encode = bytes => btoa(String.fromCharCode(...bytes)).replaceAll('+','-').replaceAll('/','_').replace(/=+$/,'');
  const random = () => encode(crypto.getRandomValues(new Uint8Array(32)));
  // One first-party restore in flight across tabs. The API keeps one short CSRF cookie per
  // browser, so a second tab starting before the first returns would break the first.
  // The lease is public (an attempt state and a deadline) and is released when that attempt
  // returns, times out or fails. Waiting tabs restore one after another.
  const LEASE_KEY='otpanda.restore.lease.v1',LEASE_MS=20000,LEASE_WAIT_MS=60000;
  // Reads the lease. down=true means shared storage cannot be read at all.
  const leaseState=()=>{let raw;try{raw=localStorage.getItem(LEASE_KEY);}catch{return {down:true};}try{const i=JSON.parse(raw);if(i&&typeof i.owner==='string'&&Number.isSafeInteger(i.until)&&i.until>Date.now()&&i.until<Date.now()+LEASE_MS+1000)return {lease:i};}catch{}return {};};
  const releaseLease=owner=>{try{const i=JSON.parse(localStorage.getItem(LEASE_KEY));if(i&&i.owner===owner)localStorage.removeItem(LEASE_KEY);}catch{}};
  // Resolves true only when this attempt owns a persisted shared lease. Resolves false when the attempt is superseded or
  // another live owner kept the lease past LEASE_WAIT_MS: the caller must not navigate.
  // The lease is a fixed 20 s from the moment of the grant. The owner cannot extend it
  // because its page navigates away, so a round trip longer than that may overlap a later tab.
  // A lease left by an earlier attempt of this same tab (watchdog, bfcache return) is ours to replace.
  const mine=new Set();
  const takeLease=async(owner,live)=>{
    mine.add(owner);
    const sleep=ms=>new Promise(r=>setTimeout(r,ms)),locks=Boolean(globalThis.navigator?.locks?.request);
    const critical=async()=>{
      const deadline=Date.now()+LEASE_WAIT_MS;let missingReadbacks=0;
      for(;;){
        if(!live()||Date.now()>=deadline)return false;
        const st=leaseState();
        if(st.down)return false;
        if(!st.lease||mine.has(st.lease.owner)){
          try{localStorage.setItem(LEASE_KEY,JSON.stringify({owner,until:Date.now()+LEASE_MS}));}catch{return false;}
          // Without Web Locks two tabs can both write; the last write wins, so wait for
          // writes in flight to land and keep the lease only if it is still ours.
          if(!locks&&typeof globalThis.setTimeout==='function'){await sleep(80+Math.floor(Math.random()*120));if(!live()){releaseLease(owner);return false;}}
          const after=leaseState();
          if(after.down)return false;
          if(!after.lease){if(++missingReadbacks>=3)return false;continue;}
          if(after.lease.owner===owner)return true;
          continue;
        }
        if(Date.now()>=deadline||typeof globalThis.setTimeout!=='function')return false;
        await sleep(Math.min(500,Math.max(50,st.lease.until-Date.now())+Math.floor(Math.random()*100)));
      }
    };
    return locks?navigator.locks.request('otpanda-restore-lease',critical):critical();
  };
  let realtime;const watchers=new Set();
  const clear = () => { protectionNumber='';try{sessionStorage.removeItem(TOGGLE_KEY);}catch{}for(const o of [...mine])releaseLease(o);mine.clear();authPendingAction='';authFailure='';dropInvite(); for(const f of [...watchers])f();watchers.clear();realtime?.suspend();assignment?.clear();rules?.clear();generation++;phoneSession=false;memoryPhoneProfile=undefined; renewalRetryAt=0;signingKey=undefined;renewal=undefined;renewing=undefined;restoring=undefined;access = undefined; expires = 0; loginPending=undefined;enrollment=undefined;googlePending=undefined;protectionPending=undefined; };
  // Bound bytes as they arrive. A post-buffer string length check is too late.
  const readBounded = async (response, limit) => {
    const advertised=response.headers?.get('content-length');
    if(advertised!==null&&advertised!==undefined&&(!/^[0-9]+$/.test(advertised)||Number(advertised)>limit))throw Error('Response too large');
    if(!response.body?.getReader)throw Error('Readable response required');
    const reader=response.body.getReader(),decoder=new TextDecoder('utf-8',{fatal:true});let size=0,text='';
    try {while(true){const {done,value}=await reader.read();if(done)break;if(!(value instanceof Uint8Array))throw Error('Byte stream required');size+=value.byteLength;if(size>limit)throw Error('Response too large');text+=decoder.decode(value,{stream:true});}return text+decoder.decode();}
    catch(error){try{await reader.cancel();}catch{}throw error;}
    finally{reader.releaseLock();}
  };
  // Factories are loaded before this closure only in a separately enabled host.
  // No bearer or ceremony is persisted or passed to Flutter.
  const assignment=typeof globalThis.OTPandaAssignmentController==='function'&&typeof globalThis.OTPandaAssignmentTransport==='function'?new globalThis.OTPandaAssignmentController(globalThis.OTPandaAssignmentTransport({access:()=>serverNow()<expires?access:undefined,generation:()=>generation,fetchImpl:(...args)=>fetch(...args),credentials:{get:options=>globalThis.navigator.credentials.get(options)}})):null;
  const rules=typeof globalThis.OTPandaRuleController==='function'?new globalThis.OTPandaRuleController(globalThis.OTPandaAssignmentTransport({rule:true,access:()=>serverNow()<expires?access:undefined,generation:()=>generation,fetchImpl:(...args)=>fetch(...args),credentials:{get:options=>globalThis.navigator.credentials.get(options)}})):null;
  // Detail routes contain opaque record identifiers only, never a proof or return URL.
  const ROUTES=['codes','settings','settings/account-security','settings/sources','settings/display','settings/sharing','settings/transfer-codes','invite','settings/about','settings/account-security/passkeys','recovery','recovery/start','recovery/finish','demo'];
  const validDetailId=value=>{
    if(!/^[A-Za-z0-9_-]{2,1366}$/.test(value))return false;
    try{const bytes=Uint8Array.from(atob(value.replaceAll('-','+').replaceAll('_','/')),c=>c.charCodeAt(0));const id=new TextDecoder('utf-8',{fatal:true}).decode(bytes);return id.length>0&&id.length<=1024&&!/[\x00-\x1f\x7f]/.test(id)&&encode(bytes)===value;}catch{return false;}
  };
  // 'sharing' is the selection-toolbar sharing panel; keep in sync with parseDetailRoute in lib/detail_routes.dart.
  const validDetailRoute=r=>{if(typeof r!=='string')return false;if(r==='sharing')return true;const p=r.split('/');return p.length===2&&p[0]==='accounts'&&validDetailId(p[1])||p.length===3&&p[0]==='unassigned-details'&&validDetailId(p[1])&&validDetailId(p[2]);};
  const ROUTE_KEY='otpanda.route.tab.v1',validRoute=r=>ROUTES.includes(r)||validDetailRoute(r);
  let route;const routeListeners=new Set();
  const persistentRoute=r=>validRoute(r)&&!r.startsWith('recovery')&&r!=='demo'&&r!=='invite';
  try{const r=sessionStorage.getItem(ROUTE_KEY);if(persistentRoute(r))route=r;}catch{}
  // One-time, neutral Gmail return marker set by the API callback redirect (?gmail=connected|refused). It carries no account,
  // mailbox or reason. It is stripped from the URL immediately, kept in memory only, and read once by takeGmailResult.
  let gmailResult='';
  // The API redirect still ends in the old '#/sources' spelling; the Sources page is 'settings/sources'. With the marker, both are
  // accepted and the old one is mapped to the current route so the user lands on the page that shows the result. Without the marker,
  // '#/sources' stays a superseded route that normalizes to codes.
  {const legacy=location.hash==='#/sources',target='#/settings/sources',m=/^\?gmail=(connected|refused)$/.exec(location.search);
    if(m&&(legacy||location.hash===target)){gmailResult=m[1];try{history.replaceState(null,'',location.pathname+target);}catch{}}}
  const routeHash=location.hash.startsWith('#/');
  if(routeHash)route=validRoute(location.hash.slice(2))?location.hash.slice(2):'codes';
  const saveRoute=()=>{try{if(persistentRoute(route))sessionStorage.setItem(ROUTE_KEY,route);else sessionStorage.removeItem(ROUTE_KEY);}catch{}};
  const routeChanged=()=>{saveRoute();for(const f of routeListeners)f();};
  const showRoute=(r,replace=false)=>{if(route==='invite'&&r!=='invite')dropInvite();if(!validRoute(r))throw Error('Known route required');route=r;const hash='#/'+r;if(location.hash!==hash)history[replace?'replaceState':'pushState'](null,'',location.pathname+location.search+hash);routeChanged();};
  const receiveRoute=()=>{captureInvite();if(!location.hash.startsWith('#/'))return;const r=location.hash.slice(2),next=validRoute(r)?r:'codes';if(route!==next||location.hash!=='#/'+next){const wasPublic=route?.startsWith('recovery')||route==='demo';showRoute(next,true);if(wasPublic&&persistentRoute(next)&&status==='idle'){let hint=false;try{hint=localStorage.getItem('otpanda-session-present')==='yes';}catch{}if(hint)Promise.resolve().then(()=>globalThis.OTPandaSession.start('restore'));}}};
  globalThis.addEventListener?.('popstate',receiveRoute);globalThis.addEventListener?.('hashchange',receiveRoute);
  Object.defineProperty(globalThis,'OTPandaNavigation',{value:Object.freeze({current:()=>route??(view===4?'settings':'codes'),go:r=>{const wasPublic=route?.startsWith('recovery')||route==='demo';showRoute(r);if(wasPublic&&persistentRoute(r)&&status==='idle'){let hint=false;try{hint=localStorage.getItem('otpanda-session-present')==='yes';}catch{}if(hint)Promise.resolve().then(()=>globalThis.OTPandaSession.start('restore'));}},listen:f=>routeListeners.add(f),unlisten:f=>routeListeners.delete(f)}),writable:false,configurable:false});
  if(routeHash){saveRoute();if(location.hash!=='#/'+route)showRoute(route,true);}
  // Native app handoff. The fragment carries only a one-use challenge and state. It is parsed strictly,
  // removed before any promise, fetch or Flutter load, and kept only in this tab's sessionStorage (10
  // minutes) until a sign-in finishes here. Nothing is forwarded except those two values to the API-owned
  // approve page, which shows its own explicit Continue. A malformed intent is dropped.
  const NATIVE_KEY='otpanda.native.intent.v1',nativeLaunch=!routeHash&&location.hash.startsWith('#native=');
  if(nativeLaunch){
    try{sessionStorage.removeItem('otpanda.extension.intent.v1');sessionStorage.removeItem('otpanda.desktop.intent.v1');}catch{}
    const intent=location.origin+location.pathname===REDIRECT&&!location.search?globalThis.OTPandaNativeIntent?.parseNativeIntent(location.hash):null;
    try{if(intent)sessionStorage.setItem(NATIVE_KEY,JSON.stringify({challenge:intent.challenge,state:intent.state,...(intent.provider?{provider:intent.provider}:{}),...(intent.remember!==undefined?{remember:intent.remember}:{}),created:Date.now()}));else sessionStorage.removeItem(NATIVE_KEY);}catch{}
  }
  // A stored intent counts only with the exact stored shape, 10 minutes of age and a strict re-parse.
  const readNativeIntent=(m,now)=>{
    const lib=globalThis.OTPandaNativeIntent;
    if(!lib||!m||typeof m!=='object'||Array.isArray(m)||!Number.isSafeInteger(m.created)||now<m.created||now-m.created>600000)return null;
    const keys=Object.keys(m);
    if(!['challenge','created','state'].every(k=>keys.includes(k))||keys.some(k=>!['challenge','created','state','provider','remember','autostarted'].includes(k)))return null;
    if((m.remember!==undefined||m.autostarted!==undefined)&&m.provider===undefined)return null;
    if(m.autostarted!==undefined&&m.autostarted!==true)return null;
    if(m.remember!==undefined&&typeof m.remember!=='boolean')return null;
    return lib.parseNativeIntent('#native=1&challenge='+m.challenge+'&state='+m.state+(m.provider!==undefined?'&provider='+m.provider:'')+(m.remember!==undefined?'&remember='+(m.remember?'1':'0'):''));
  };
  // The native app has no Google services: go straight to the web Google sign-in, once. The attempt is
  // marked before navigating, so a failed or cancelled sign-in lands on the normal chooser, not a loop.
  const nativeGoogleAutostart=async()=>{
    let m;try{m=JSON.parse(sessionStorage.getItem(NATIVE_KEY)??'null');}catch{return false;}
    const intent=readNativeIntent(m,Date.now());
    if(!intent||intent.provider!=='google'||m.autostarted)return false;
    try{sessionStorage.setItem(NATIVE_KEY,JSON.stringify({...m,autostarted:true}));}catch{return false;}
    await Promise.resolve();
    try{await globalThis.OTPandaSession.start('google',intent.remember!==false);}catch{return false;}
    return true;
  };
  const continueNative=()=>{
    let m;try{m=JSON.parse(sessionStorage.getItem(NATIVE_KEY)??'null');sessionStorage.removeItem(NATIVE_KEY);}catch{return false;}
    const lib=globalThis.OTPandaNativeIntent,now=Date.now();
    const intent=readNativeIntent(m,now);
    if(!intent)return false;
    location.assign(lib.nativeApproveUrl(intent));return true;
  };
  // Browser-extension handoff. The fragment carries a PKCE challenge, state and a redirect KEY. It is parsed
  // strictly, removed before any promise, fetch or Flutter load, and kept only in this tab's sessionStorage
  // (10 minutes). Nothing happens until the signed-in user clicks Connect: only that click calls begin.
  const EXT_KEY='otpanda.extension.intent.v1',extensionLaunch=!routeHash&&location.hash.startsWith('#extension=');
  if(extensionLaunch){
    try{sessionStorage.removeItem(NATIVE_KEY);sessionStorage.removeItem('otpanda.desktop.intent.v1');}catch{}
    const intent=location.origin+location.pathname===REDIRECT&&!location.search?globalThis.OTPandaExtensionIntent?.parseExtensionIntent(location.hash):null;
    try{if(intent)sessionStorage.setItem(EXT_KEY,JSON.stringify({challenge:intent.challenge,state:intent.state,redirect:intent.redirect,created:Date.now()}));else sessionStorage.removeItem(EXT_KEY);}catch{}
  }
  const readExtIntent=()=>{
    const lib=globalThis.OTPandaExtensionIntent;let m;
    try{m=JSON.parse(sessionStorage.getItem(EXT_KEY)??'null');}catch{return null;}
    const now=Date.now();
    if(!lib||!m||typeof m!=='object'||Array.isArray(m)||!Number.isSafeInteger(m.created)||now<m.created||now-m.created>600000||Object.keys(m).sort().join(',')!=='challenge,created,redirect,state')return null;
    return lib.parseExtensionIntent('#extension=1&challenge='+m.challenge+'&state='+m.state+'&redirect='+m.redirect);
  };
  const dropExtIntent=()=>{try{sessionStorage.removeItem(EXT_KEY);}catch{}};
  const DESK_KEY='otpanda.desktop.intent.v1',desktopLaunch=!routeHash&&location.hash.startsWith('#desktop=');
  if(desktopLaunch){
    dropExtIntent();try{sessionStorage.removeItem(NATIVE_KEY);}catch{}
    const intent=location.origin+location.pathname===REDIRECT&&!location.search?globalThis.OTPandaDesktopIntent?.parseDesktopIntent(location.hash):null;
    try{if(intent)sessionStorage.setItem(DESK_KEY,JSON.stringify({...intent,created:Date.now()}));else sessionStorage.removeItem(DESK_KEY);}catch{}
  }
  const readDesktopIntent=()=>{
    let m;try{m=JSON.parse(sessionStorage.getItem(DESK_KEY)??'null');}catch{return null;}
    const now=Date.now(),lib=globalThis.OTPandaDesktopIntent;
    if(!lib||!m||typeof m!=='object'||Array.isArray(m)||Object.keys(m).sort().join(',')!=='challenge,created,redirect_uri,state'||!Number.isSafeInteger(m.created)||now<m.created||now-m.created>600000)return null;
    return lib.parseDesktopIntent('#'+new URLSearchParams({desktop:'1',challenge:m.challenge,state:m.state,redirect_uri:m.redirect_uri}));
  };
  const dropDesktopIntent=()=>{try{sessionStorage.removeItem(DESK_KEY);}catch{}};
  let desktopConnecting=false;
  const dropHandoffIntents=()=>{dropExtIntent();dropDesktopIntent();try{sessionStorage.removeItem(NATIVE_KEY);}catch{}};
  const pending = (routeHash||nativeLaunch||extensionLaunch||desktopLaunch)?'':location.hash;
  if(pending||nativeLaunch||extensionLaunch||desktopLaunch) history.replaceState(null, '', location.pathname + location.search);
  let saved;
  if (pending) { try { saved = sessionStorage.getItem(KEY); sessionStorage.removeItem(KEY); } catch {} }
  // First-party restore, optionally carrying a one-time link result to show once.
  const startRestore=async notice=>{
    const verifier=random(),state=random(),attempt=generation;status='restoring';
    const challenge=encode(new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(verifier))));
    if(attempt!==generation)return;
    if(!await takeLease(state,()=>attempt===generation)){if(attempt===generation)status='session-paused';return;}
    if(attempt!==generation){releaseLease(state);return;}
    try{sessionStorage.setItem(KEY,JSON.stringify({verifier,state,restore:true,...(route&&route!=='invite'?{route}:{}),...(sharingEnabled&&route==='invite'?{inviteContinuation:true}:{}),created:Date.now(),...(LINK_NOTICES.includes(notice)?{linkNotice:notice}:{})}));
    inviteToken=undefined;inviteBound=undefined;inviteIdentity=undefined;inviteAutomatic=false;location.assign(API+'/auth/restore?'+new URLSearchParams({challenge,state,redirect_uri:REDIRECT,restore_v:'1'}));}catch(err){releaseLease(state);throw err;}
  };
  // A link return counts only with a live marker whose state matches. Anything
  // else returns false and goes through the ordinary (strict) parsing.
  const linkReturn=async (pending,hasOrdinaryRecord)=>{
    let m;try{m=JSON.parse(sessionStorage.getItem(LINK_KEY)??'null');}catch{return false;}
    const now=Date.now();
    if(!m||typeof m!=='object'||!/^[A-Za-z0-9_-]{43}$/.test(m.state)||!Number.isSafeInteger(m.created)||now<m.created||!validRoute(m.route))return false;
    if(location.origin+location.pathname!==REDIRECT||location.search||pending.length>8192)return false;
    const values=new URLSearchParams(pending.slice(1)),keys=[...values.keys()].sort().join(','),state=values.get('state');
    const consume=()=>{try{sessionStorage.removeItem(LINK_KEY);}catch{}route=m.route;saveRoute();};
    // A link that ended, or came back too late, only restores the session and
    // says so. It never accepts a token, state or sign-in from the hash.
    const ended=async(notice='restart')=>{consume();await startRestore(notice);return true;};
    // Success needs a fresh marker (10 minutes) and the exact state.
    const fresh=now-m.created<=600000;
    if(keys==='google,state'&&state===m.state){
      if(!fresh)return ended();
      // A matching state that is not a valid pending link ends the attempt and
      // restores; it must not fall through to the sign-in parser.
      let g;try{g=JSON.parse(values.get('google'));}catch{return ended();}
      if(!g||typeof g!=='object'||Object.keys(g).sort().join(',')!=='email,expiresAt,kind,token'||g.kind!=='link-only'||!/^otpda_[A-Za-z0-9_-]{55}$/.test(g.token)||typeof g.email!=='string'||g.email.length>254||!Number.isSafeInteger(g.expiresAt)||g.expiresAt<=now||g.expiresAt>now+600000)return ended();
      consume();googlePending={...g,linkOnly:true};entryEmail=g.email;status='google-link-only';return true;
    }
    if(keys==='link,state')return ended(['restart','mismatch'].includes(values.get('link'))?values.get('link'):'restart');
    // A link-shaped return with a live marker never reaches the sign-in parser,
    // whatever its state: restore only, hint kept, unknown reason means restart.
    // The ordinary failure shape, but only when no ordinary sign-in is in
    // flight (it saves its own record first) and a link marker exists.
    if(keys==='auth,state'&&['restart','retry'].includes(values.get('auth'))&&!hasOrdinaryRecord)return ended();
    return false;
  };
  const ready = (async () => {
    if (!pending) {
      if(!route?.startsWith('recovery')&&route!=='demo'){if(await restorePhoneSession())return;if(phoneSession)return;}
      // This hint describes an active session, not remembered-device recognition.
      let sessionPresent=false;try{sessionPresent=localStorage.getItem('otpanda-session-present')==='yes';}catch{}
      if(sessionPresent&&!route?.startsWith('recovery')&&route!=='demo'){const verifier=random(),state=random(),attempt=generation;status='restoring';const challenge=encode(new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(verifier))));if(attempt!==generation)return;if(!await takeLease(state,()=>attempt===generation)){if(attempt===generation)status='session-paused';return;}if(attempt!==generation){releaseLease(state);return;}try{if(localStorage.getItem('otpanda-session-present')!=='yes'){releaseLease(state);status='sign-in-required';return;}}catch{}try{sessionStorage.setItem(KEY,JSON.stringify({verifier,state,restore:true,...(route&&route!=='invite'?{route}:{}),...(sharingEnabled&&route==='invite'?{inviteContinuation:true}:{}),created:Date.now()}));inviteToken=undefined;inviteBound=undefined;inviteIdentity=undefined;inviteAutomatic=false;location.assign(API+'/auth/restore?'+new URLSearchParams({challenge,state,redirect_uri:REDIRECT,restore_v:'1'}));}catch(err){releaseLease(state);throw err;}}
      if(!sessionPresent&&!route?.startsWith('recovery')&&route!=='demo'&&await nativeGoogleAutostart())return;
      return;
    }
    if(pending==='#auth=logout-incomplete&state='){forgetProfile();try{localStorage.removeItem('otpanda-session-present');}catch{}clear();status='logout-incomplete';return;}
    if(/^#(google|link|auth)=/.test(pending)&&await linkReturn(pending,Boolean(saved)))return;
    status = 'restoring';const attempt=generation;
    try {
      if(!saved){authFailureStage='missing-attempt';throw Error();}
      if (location.origin + location.pathname !== REDIRECT || location.search || pending.length > 8192) throw Error();
      const values = new URLSearchParams(pending.slice(1));
      const state=values.get('state'),p=JSON.parse(saved),now=Date.now();
      if(Number.isSafeInteger(p.created)&&now>=p.created&&now-p.created>((values.has('signup')||values.has('auth'))?900000:300000)){authFailureStage='expired';throw Error();}
      if(!/^[A-Za-z0-9_-]{43}$/.test(state)||state!==p.state||!/^[A-Za-z0-9_-]{43}$/.test(p.verifier)||!Number.isSafeInteger(p.created)||now<p.created||now-p.created>((values.has('signup')||values.has('auth'))?900000:300000))throw Error();
      if(p.action==='google')authPendingAction='google';
      if(p.route!==undefined&&!validRoute(p.route)){if(typeof p.route!=='string'||! /^[a-z]+(?:\/[a-z-]+)*$/.test(p.route))throw Error();p.route='codes';}
      if(p.linkNotice!==undefined&&!LINK_NOTICES.includes(p.linkNotice))throw Error();
      if(p.route!==undefined){route=p.route;saveRoute();}
      if(p.inviteContinuation===true&&sharingEnabled){const v=storedInvite();if(v){inviteToken=v.token;inviteAutomatic=p.inviteAuto===true;}showRoute('invite',true);}
      if([...values.keys()].sort().join(',')==='auth,state'){
        const value=values.get('auth');if(!['email-sent','email-invalid','code-invalid','restart','retry','existing-account','sign-in','legacy-account'].includes(value))throw Error();
        releaseLease(state);
        entryEmail=typeof p.email==='string'&&p.email.length<=254?p.email:'';
        if((value==='retry'||value==='restart')&&!p.restoreRetried&&typeof globalThis.setTimeout==='function'){
          status='restoring';view=p.view??view;
          await new Promise(resolve=>setTimeout(resolve,1000+Math.floor(Math.random()*1000)));
          if(attempt!==generation)return;
          const verifier=random(),state=random(),challenge=encode(new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(verifier))));
          if(attempt!==generation)return;
          if(!await takeLease(state,()=>attempt===generation)){if(attempt===generation)status='session-paused';return;}
          if(attempt!==generation){releaseLease(state);return;}
          try{sessionStorage.setItem(KEY,JSON.stringify({verifier,state,restore:true,...(route&&route!=='invite'?{route}:{}),...(sharingEnabled&&route==='invite'?{inviteContinuation:true}:{}),created:Date.now(),view,restoreRetried:true,...(p.linkNotice?{linkNotice:p.linkNotice}:{})}));
          inviteToken=undefined;inviteBound=undefined;inviteIdentity=undefined;inviteAutomatic=false;location.assign(API+'/auth/restore?'+new URLSearchParams({challenge,state,redirect_uri:REDIRECT,restore_v:'1'}));}catch(err){releaseLease(state);throw err;}return;
        }
        if(value==='sign-in'){forgetProfile();try{localStorage.removeItem('otpanda-session-present');}catch{}}
        if(['existing-account','sign-in','legacy-account'].includes(value)){inviteAutomatic=false;p.inviteAuto=false;}
        status=value==='email-sent'?'email-code':value==='sign-in'?'sign-in-required':value;
        if(['restart','retry'].includes(value))authFailure='sign-in-interrupted';
        // A remembered restore that found no session: the native app asked for Google, so try it once.
        if(['sign-in','restart'].includes(value)&&attempt===generation&&await nativeGoogleAutostart())return;
        return;
      }
      if([...values.keys()].sort().join(',')==='protection,state'){
        const q=JSON.parse(values.get('protection'));if(Object.keys(q).sort().join(',')!=='expiresAt,pendingId,token'||!/^otpda_[A-Za-z0-9_-]{55}$/.test(q.token)||typeof q.pendingId!=='string'||q.pendingId.length>128||!Number.isSafeInteger(q.expiresAt)||q.expiresAt<=now||q.expiresAt>now+600000)throw Error();protectionPending={...q,saved:p};status='extra-verification';return;
      }
      if([...values.keys()].sort().join(',')==='google,state'){
        const g=JSON.parse(values.get('google'));if(Object.keys(g).sort().join(',')!=='email,expiresAt,kind,token'||!/^otpda_[A-Za-z0-9_-]{55}$/.test(g.token)||!['link','email'].includes(g.kind)||typeof g.email!=='string'||g.email.length>254||!Number.isSafeInteger(g.expiresAt)||g.expiresAt<=now||g.expiresAt>now+600000)throw Error();googlePending={...g,saved:p};entryEmail=g.email;status=g.kind==='email'?'google-email':'google-link';return;
      }
      if(['login,state','signup,state'].includes([...values.keys()].sort().join(','))){
        const registration=values.has('signup');
        const encoded=values.get(registration?'signup':'login');if(!/^[A-Za-z0-9_-]{1,6000}$/.test(encoded))throw Error();
        const c=JSON.parse(new TextDecoder('utf-8',{fatal:true}).decode(Uint8Array.from(atob(encoded.replaceAll('-','+').replaceAll('_','/')),v=>v.charCodeAt(0))));
        if(Object.keys(c).sort().join(',')!=='expiresAt,options,token'||!/^otpda_[A-Za-z0-9_-]{55}$/.test(c.token)||!Number.isSafeInteger(c.expiresAt))throw Error();
        if(c.expiresAt<=now||c.expiresAt>now+CHALLENGE_MAX_AHEAD){clear();status='check-clock-or-restart';return;}
        const o=c.options;
        if(registration){
          if(!o||Object.keys(o).some(k=>!['rp','user','challenge','pubKeyCredParams','timeout','attestation','excludeCredentials','authenticatorSelection','extensions','hints'].includes(k))||o.rp?.id!=='otpanda.github.io'||o.rp.name!=='OTPanda'||typeof o.user?.id!=='string'||!/^[A-Za-z0-9_-]{1,128}$/.test(o.user.id)||typeof o.user.name!=='string'||o.user.name.length>254||typeof o.user.displayName!=='string'||o.user.displayName.length>254||!/^[A-Za-z0-9_-]{43}$/.test(o.challenge)||o.timeout!==120000||o.attestation!=='none'||o.authenticatorSelection?.residentKey!=='required'||o.authenticatorSelection?.userVerification!=='required'||!Array.isArray(o.pubKeyCredParams)||o.pubKeyCredParams.length!==2||o.pubKeyCredParams.some(v=>v.type!=='public-key'||![-7,-257].includes(v.alg))||!Array.isArray(o.excludeCredentials)||o.excludeCredentials.length||(o.extensions&&Object.keys(o.extensions).some(k=>k!=='credProps'||o.extensions[k]!==true))||(o.hints&&(!Array.isArray(o.hints)||o.hints.length)))throw Error();
        }else{
const o=c.options;if(!o||Object.keys(o).some(k=>!['rpId','challenge','timeout','userVerification','allowCredentials','extensions'].includes(k))||o.rpId!=='otpanda.github.io'||o.userVerification!=='required'||!/^[A-Za-z0-9_-]{43}$/.test(o.challenge)||o.timeout!==120000||(o.allowCredentials!==undefined&&(!Array.isArray(o.allowCredentials)||o.allowCredentials.length))||(o.extensions!==undefined&&Object.keys(o.extensions).length))throw Error();
        }
        loginPending={ceremony:c,saved:p,registration};status=registration?'signup-ready':'passkey-ready';
        // A valid login callback can prompt immediately at the app RP. Keep a
        // deliberate retry only if the browser requires a new user gesture.
        if(!registration&&globalThis.navigator?.credentials?.get){Promise.resolve().then(()=>globalThis.OTPandaSession.passkey(true));}return;
      }
      if (!['code,state','code,enrollment,state'].includes([...values.keys()].sort().join(','))) throw Error();
      if(p.view !== undefined && !validView(p.view))throw Error();
      view=p.view??view;
      const code=values.get('code');if(!/^otpda_[A-Za-z0-9_-]{55}$/.test(code))throw Error();
      releaseLease(state);
      authFailureStage='exchange-unavailable';
      let candidateKey, publicKey;
      try {
        const pair=await crypto.subtle.generateKey({name:'ECDSA',namedCurve:'P-256'},false,['sign','verify']);
        publicKey=encode(new Uint8Array(await crypto.subtle.exportKey('raw',pair.publicKey)));
        candidateKey=pair.privateKey;
      } catch {} // Unsupported crypto uses the existing first-party restore path.
      if(attempt!==generation)return;
      const response = await fetch(API+'/auth/exchange', {method:'POST', credentials:'omit', cache:'no-store', redirect:'error', headers:{'Content-Type':'application/json'}, body:JSON.stringify({code,verifier:p.verifier,redirect_uri:REDIRECT,access_window:900,...(publicKey?{renewal_key:publicKey}:{})})});
      if (!response.ok) {authFailureStage=response.status===429?'rate-limited':response.status>=500?'service-unavailable':'exchange-rejected';throw Error();}
      authFailureStage='invalid-response';
      const result = JSON.parse(await readBounded(response,4096));
      const nextOffset=validateAccess(result);
      if(attempt!==generation)return;
      try{localStorage.setItem('otpanda-session-present','yes');}catch{}
      if(p.restore!==true)clearPhoneProfile();serverOffset=nextOffset;access=result.access;expires=result.accessExpiresAt;status='restored';describeSession();realtime?.nudge();if(p.linkNotice)linkResult=p.linkNotice;
      if(candidateKey&&validRenewal(result.renewal,result.access)&&result.renewal.firstPartyExpiresAt!==undefined) {signingKey=candidateKey;renewal=result.renewal;}
      const grant=values.get('enrollment');if(grant&&/^otpda_[A-Za-z0-9_-]{55}$/.test(grant))enrollment=grant;
      continueNative();
    } catch { if(attempt===generation){forgetProfile();try{localStorage.removeItem('otpanda-session-present');}catch{}clear();authFailure=authFailureStage;status='sign-in-required';if(await nativeGoogleAutostart())return;} } finally {if(attempt===generation)authPendingAction='';}
  })();
  // Requests send access_window:900 to opt in to the 15 minute access life; the API gives 5 minutes to clients that do not. Accept either lifetime.
  // Access lifetime the API may issue: 5 min (previous) or 15 min. Anything else is rejected; the renewal delta must equal one of them exactly.
  const ACCESS_WINDOWS_MS=[300000,900000],ACCESS_MAX_MS=900000;
  function validateAccess(result,tabKey=false) {
    const clock=result?.renewal?.serverTime;
    if(clock!==undefined&&(!Number.isSafeInteger(clock)||clock<0))throw Error('Invalid server clock');
    const now=clock??serverNow();
    if(!result||!['access,accessExpiresAt','access,accessExpiresAt,renewal'].includes(Object.keys(result).sort().join(','))||!/^otpda_[A-Za-z0-9_-]{55}$/.test(result.access)||!Number.isSafeInteger(result.accessExpiresAt)||result.accessExpiresAt<=now||result.accessExpiresAt>now+ACCESS_MAX_MS)throw Error('Invalid session response');
    if(result.renewal!==undefined&&(!ACCESS_WINDOWS_MS.includes(result.accessExpiresAt-clock)||!validRenewal(result.renewal,result.access,now,tabKey)))throw Error('Invalid renewal response');
    return clock===undefined?serverOffset:clock-Date.now();
  }
  function validRenewal(value,token,now=serverNow(),tabKey=false) {
    return value&&Number.isSafeInteger(value.serverTime)&&value.serverTime>=0&&['firstPartyExpiresAt,handleId,lineageId,serverTime','handleId,lineageId,serverTime'].includes(Object.keys(value).sort().join(','))&&/^[A-Za-z0-9_-]{8,64}$/.test(value.lineageId)&&/^[A-Za-z0-9_-]{8,64}$/.test(value.handleId)&&token.slice(6,18)===value.handleId&&(value.firstPartyExpiresAt===undefined||(Number.isSafeInteger(value.firstPartyExpiresAt)&&(tabKey?value.firstPartyExpiresAt>0:value.firstPartyExpiresAt>now)&&value.firstPartyExpiresAt<=now+30*86400000));
  }
  function ordinaryLogout(){clearPhoneProfile();phoneSession=false;dropHandoffIntents();showRoute('codes',true);resetReadRestore();forgetView();forgetProfile();try{localStorage.removeItem('otpanda-session-present');}catch{}clear();status='idle';try{sessionStorage.removeItem(KEY);}catch{}location.assign(API+'/auth/device/logout');}
  async function finishPhoneLogout(){
    if(!phoneSession){ordinaryLogout();return true;}
    generation++;phoneLoggingOut=true;let confirmed=false;
    // Bound renewal and logout together. Always clear local custody, including offline.
    const controller=new AbortController();const timeout=setTimeout(()=>controller.abort(),8000);
    try{
      await Promise.race([restorePhoneSession(true),new Promise((_,reject)=>controller.signal.addEventListener('abort',()=>reject(Error('timeout')),{once:true}))]);
      if(access&&serverNow()<expires){const r=await fetch(API+'/auth/phone-session/logout',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',signal:controller.signal,headers:{Authorization:'Bearer '+access}});confirmed=r.status===204;}
    }catch{}finally{clearTimeout(timeout);clearPhoneProfile();dropHandoffIntents();showRoute('codes',true);resetReadRestore();forgetView();forgetProfile();try{localStorage.removeItem('otpanda-session-present');sessionStorage.removeItem(KEY);}catch{}clear();phoneLoggingOut=false;status=confirmed?'signed-out':'logout-incomplete';}
    return confirmed;
  }
  async function resumePhoneLocked(cell,p,attempt,epoch){
    if(p?.v!==1||p.epoch!==epoch||p.key?.type!=='private'||p.key.extractable!==false||!p.renewal?.lineageId||!p.renewal?.handleId){await cell.clear();return false;}
    if(attempt!==generation||epoch!==phoneEpoch())return false;
    if(Number.isFinite(p.clockOffset)&&Math.abs(p.clockOffset)<=300000)serverOffset=p.clockOffset;
    for(let retry=0;retry<2;retry++){
      const deadline=serverNow()+30000,head=p.renewal.handleId;
      const message=new TextEncoder().encode(['otpanda-renew-resume-v1','POST /auth/renew',p.renewal.lineageId,head,String(deadline)].join('\n'));
      const signature=encode(new Uint8Array(await crypto.subtle.sign({name:'ECDSA',hash:'SHA-256'},p.key,message)));
      if(attempt!==generation||epoch!==phoneEpoch())return false;
      const {response,body}=await boundedRead(API+'/auth/renew',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{'Content-Type':'application/json'},body:JSON.stringify({lineage_id:p.renewal.lineageId,handle_id:head,expires_at:deadline,signature,access_window:900})},4096);
      if(attempt!==generation||epoch!==phoneEpoch())return false;
      const result=JSON.parse(body);
      if(response.status===409&&retry===0&&result.error==='renewed_elsewhere'&&/^[A-Za-z0-9_-]{8,64}$/.test(result.handleId)&&result.handleId!==head){p.renewal={...p.renewal,handleId:result.handleId};await cell.write(p);continue;}
      if(response.status===401||response.status===403){await cell.clear();phoneSession=false;clear();status='sign-in-required';return false;}
      if(response.status!==200)return false;
      const offset=validateAccess(result,true);
      if(!result.renewal||result.renewal.lineageId!==p.renewal.lineageId||result.renewal.handleId===head)throw Error('Invalid phone successor');
      p.renewal=result.renewal;p.clockOffset=offset;await cell.write(p);
      if(attempt!==generation||epoch!==phoneEpoch())return false;
      serverOffset=offset;access=result.access;expires=result.accessExpiresAt;signingKey=p.key;renewal=result.renewal;phoneSession=true;phoneActiveEpoch=epoch;status='restored';describeSession();return true;
    }return false;
  }
  async function restorePhoneSession(userRequest=false){
    const requester=globalThis.OTPandaPhoneRequester?.create();if(!requester?.withSession)return false;
    if(phoneSession&&phoneActiveEpoch!==phoneEpoch()){clear();status='sign-in-required';return false;}
    if(phoneSession&&access&&serverNow()<expires-60000)return true;
    const attempt=generation,epoch=phoneEpoch();
    try{return await requester.withSession(async cell=>{const p=memoryPhoneProfile??await cell.read();if(!p)return false;phoneSession=true;const target=memoryPhoneProfile?{write:async v=>{memoryPhoneProfile=v;},clear:async()=>{memoryPhoneProfile=undefined;}}:cell;return resumePhoneLocked(target,p,attempt,epoch);});}
    catch{if(phoneSession)status=access&&serverNow()<expires?'restored':'session-paused';return false;}
  }
  async function restoreAfterUnauthorized() {
    if(phoneSession){access=undefined;expires=0;await restorePhoneSession(true);return;}
    dropHandoffIntents();clear();status='session-paused';
    // Persist only a cooldown timestamp across the first-party redirect, never access.
    try {
      const previous=Number(sessionStorage.getItem(READ_RESTORE_KEY));
      if(Number.isSafeInteger(previous)&&previous>0&&Date.now()-previous<60000){status='sign-in-required';return;}
      sessionStorage.setItem(READ_RESTORE_KEY,String(Date.now()));
    } catch { status='sign-in-required';return; } // Without a durable guard, do not risk a redirect loop.
    await restoreSession();
  }
  async function restoreSession() {
    if(restoring)return restoring;
    if(Date.now()<renewalRetryAt)return false;
    const attempt=generation;
    status='restoring';
    restoring=(async()=>{
      const verifier=random(),state=random(),challenge=encode(new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(verifier))));
      if(attempt!==generation)return false;
      const navigate=async()=>{
        if(!await takeLease(state,()=>attempt===generation))return false;
        if(attempt!==generation){releaseLease(state);return false;}
        try{sessionStorage.setItem(KEY,JSON.stringify({verifier,state,restore:true,...(route&&route!=='invite'?{route}:{}),...(sharingEnabled&&route==='invite'?{inviteContinuation:true}:{}),created:Date.now(),view}));
        inviteToken=undefined;inviteBound=undefined;inviteIdentity=undefined;inviteAutomatic=false;location.assign(API+'/auth/restore?'+new URLSearchParams({challenge,state,redirect_uri:REDIRECT,restore_v:'1'}));}catch(err){releaseLease(state);throw err;}
        if(typeof globalThis.setTimeout==='function')setTimeout(()=>{if(attempt===generation&&status==='restoring'){releaseLease(state);restoring=undefined;renewalRetryAt=Date.now()+10000;status=serverNow()<expires?'restored':access?'session-paused':'sign-in-required';}},8000);
        return false;
      };
      return globalThis.navigator?.locks?.request?await navigator.locks.request('otpanda-firstparty-restore',navigate):await navigate();
    })().catch(()=>{if(attempt===generation){status='session-paused';restoring=undefined;}return false;});
    return restoring;
  }
  async function boundedRead(url,options,limit){
    const abort=new AbortController();let timer;
    const pending=(async()=>{const response=await fetch(url,{...options,signal:abort.signal});return {response,body:response.status===429?'':await readBounded(response,limit)};})();
    try{return await Promise.race([pending,new Promise((_,reject)=>{timer=setTimeout(()=>{abort.abort();reject(Error('Request timeout'));},15000);})]);}finally{clearTimeout(timer);}
  }
  async function maintainSession(userRequest=false) {
    if(!access||!['restored','session-paused','restoring'].includes(status))return false;
    if(restoring)return restoring;
    if(phoneSession)return restorePhoneSession(userRequest);
    const now=serverNow(),visible=globalThis.document?.visibilityState==='visible',active=userRequest||visible;
    const lapsed=now>=expires;
    // Returning after the 5-minute access life: the tab's memory-only key signs the lineage head (no bearer, no
    // navigation). Without a key/lineage the existing first-party redirect remains the fallback.
    if(lapsed&&!(active&&signingKey&&renewal)){if(active&&Date.now()>=renewalRetryAt)return restoreSession();status='session-paused';return false;}
    if(!active||(!lapsed&&expires-now>60000))return true;
    if(!signingKey||!renewal)return true;
    // A signed cross-site response cannot extend the first-party cookie lifetime.
    if(Date.now()<renewalRetryAt)return !lapsed;
    // The signed key, not the first-party cookie, authorizes a live tab: cookie expiry alone never navigates.
    // It only matters on reload, a new tab or a lost key (those still use the first-party restore).
    if(renewing)return renewing;
    const attempt=generation,oldAccess=access,oldRenewal=renewal,key=signingKey;
    renewing=(async()=>{
      let responded=false;
      try {
        const expiresAt=serverNow()+30000;
        const message=new TextEncoder().encode([lapsed?'otpanda-renew-resume-v1':'otpanda-renew-v1','POST /auth/renew',oldRenewal.lineageId,oldRenewal.handleId,String(expiresAt)].join('\n'));
        const signature=encode(new Uint8Array(await crypto.subtle.sign({name:'ECDSA',hash:'SHA-256'},key,message)));
        if(attempt!==generation)return false;
        const renewalRead=await boundedRead(API+'/auth/renew',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:lapsed?{'Content-Type':'application/json'}:{'Content-Type':'application/json',Authorization:'Bearer '+oldAccess},body:JSON.stringify(lapsed?{lineage_id:oldRenewal.lineageId,handle_id:oldRenewal.handleId,expires_at:expiresAt,signature,access_window:900}:{lineage_id:oldRenewal.lineageId,expires_at:expiresAt,signature,access_window:900})},4096);const response=renewalRead.response;responded=true;
        if(response.status===429){renewalRetryAt=Date.now()+60000;return serverNow()<expires;}
        if(!response.ok)throw Error('Renewal refused');
        const result=JSON.parse(renewalRead.body);const nextOffset=validateAccess(result,true);
        if(!result.renewal||result.renewal.lineageId!==oldRenewal.lineageId||result.renewal.handleId===oldRenewal.handleId||(oldRenewal.firstPartyExpiresAt!==undefined&&(result.renewal.firstPartyExpiresAt===undefined||result.renewal.firstPartyExpiresAt<oldRenewal.firstPartyExpiresAt)))throw Error('Invalid successor');
        if(attempt!==generation||oldAccess!==access)return false;
        serverOffset=nextOffset;access=result.access;expires=result.accessExpiresAt;renewal=result.renewal;status='restored';describeSession();return true;
      } catch {
        if(attempt!==generation)return false;
        // Away-and-back with no server answer at all (offline): keep the key and retry shortly, never navigate.
        if(lapsed&&!responded){renewalRetryAt=Date.now()+10000;return false;}
        // A lost response may have spent this handle. Keep its existing read
        // authority until expiry, but never retry it or navigate on a blip.
        signingKey=undefined;renewal=undefined;
        return serverNow()<expires;
      } finally {if(attempt===generation)renewing=undefined;}
    })();
    return renewing;
  }
  if(typeof globalThis.addEventListener==='function'){
    globalThis.addEventListener('pageshow',e=>{if(e.persisted){restoring=undefined;renewing=undefined;renewalRetryAt=0;if(access)status=serverNow()<expires?'restored':'session-paused';}});
  }
  const assertion=async c=>{
    const o=c.options;
    if(!/^otpda_[A-Za-z0-9_-]{55}$/.test(c.token)||o?.rpId!=='otpanda.github.io'||o.userVerification!=='required'||!/^[A-Za-z0-9_-]{43}$/.test(o.challenge)||!Array.isArray(o.allowCredentials)||o.allowCredentials.length>50||!Number.isSafeInteger(c.expiresAt)||c.expiresAt<=Date.now()||c.expiresAt>Date.now()+CHALLENGE_MAX_AHEAD)throw Error('Invalid passkey verification');
    return assertionOptions(o,Math.min(120000,c.expiresAt-Date.now()));
  };
  const assertionOptions=async(o,timeout)=>{
    const decode=v=>Uint8Array.from(atob(v.replaceAll('-','+').replaceAll('_','/')),c=>c.charCodeAt(0));
    const credential=await navigator.credentials.get({publicKey:{rpId:'otpanda.github.io',challenge:decode(o.challenge),userVerification:'required',timeout,allowCredentials:o.allowCredentials.map(v=>({type:'public-key',id:decode(v.id)}))}});if(!credential)throw Error('Passkey verification cancelled');
    return{id:credential.id,rawId:encode(new Uint8Array(credential.rawId)),type:credential.type,clientExtensionResults:credential.getClientExtensionResults(),response:{clientDataJSON:encode(new Uint8Array(credential.response.clientDataJSON)),authenticatorData:encode(new Uint8Array(credential.response.authenticatorData)),signature:encode(new Uint8Array(credential.response.signature)),userHandle:credential.response.userHandle?encode(new Uint8Array(credential.response.userHandle)):null}};
  };
  const importAdapters=globalThis.OTPandaImportAdapters;
  const importJournal=importAdapters?.browserImportJournal();
  const importTransport=importAdapters?.browserImportTransport({
    maintain:()=>maintainSession(true), current:()=>status==='restored'&&!profileRevoked,
    access:()=>serverNow()<expires?access:undefined,generation:()=>generation,
    assertion,fetchImpl:(...a)=>fetch(...a),api:API,
  });
  // Optional recovery bridge, loaded before this file. It gets narrow capabilities
  // only; the access token stays in this closure and is never handed to Flutter.
  const recovery=typeof globalThis.OTPandaRecoveryFactory==='function'?Object.freeze(globalThis.OTPandaRecoveryFactory({api:API,access:()=>serverNow()<expires?access:undefined,generation:()=>generation,readBounded,encode,decode:v=>Uint8Array.from(atob(v.replaceAll('-','+').replaceAll('_','/')),c=>c.charCodeAt(0)),random,fetchImpl:(...args)=>fetch(...args),credentials:{get:o=>navigator.credentials.get(o),create:o=>navigator.credentials.create(o)},storage:sessionStorage})):undefined;
  // Display metadata must never change authentication success or failure.
  function describeSession(){try{void Promise.resolve(recovery?.describeSelf?.()).catch(()=>{});}catch{}}
  ready.then(()=>{if(typeof history.pushState==='function'&&(status==='restored'||(!pending&&status==='idle')))showRoute(route??(view===4?'settings':'codes'),true);},()=>{});
  // Optional realtime change hints. Inert unless realtime-client.js was loaded first. The hint carries no data:
  // listeners only re-read through the normal authorized reads. The ticket 401 path reuses the ordinary session read.
  const realtimeListeners=new Set(),connectionListeners=new Set();let lostShown=false;
  if(typeof globalThis.OTPandaRealtime?.create==='function'&&typeof globalThis.WebSocket==='function'){
    realtime=globalThis.OTPandaRealtime.create({api:API,fetch:(...a)=>fetch(...a),WebSocket:globalThis.WebSocket,document:globalThis.document,window:globalThis,epoch:()=>generation,
      getAccess:async()=>{if(!['restored','session-paused','restoring'].includes(status))return undefined;if(!await maintainSession(false))return undefined;return serverNow()<expires?access:undefined;},
      onUnauthorized:async()=>{await globalThis.OTPandaSession.read('/v1/manage/session');},
      onChanged:reason=>{for(const f of [...realtimeListeners]){try{f(reason);}catch{}}},
      onConnection:c=>{for(const f of [...connectionListeners]){try{f(c);}catch{}}const lost=c.status==='lost';if(lost===lostShown)return;lostShown=lost;for(const f of [...realtimeListeners]){try{f(lost?'connection-lost':'connection-restored');}catch{}}}});
  }
  Object.defineProperty(globalThis,'OTPandaSession',{value:Object.freeze({
    ready,
    recovery,
    // Inactive until requester UI qualification. Reuse the existing exchange
    // consumer and validators. Never receive raw access from the requester.
    phoneClaim:(remember=true)=>phoneClaimFlight??=(async()=>{
      await ready;if(access){if(phoneSession){await globalThis.OTPandaPhoneRequester?.create()?.complete();return;}throw Error('Already signed in');}
      const requester=globalThis.OTPandaPhoneRequester?.create();if(!requester?.withSession)throw Error('Phone sign-in unavailable');
      const attempt=generation,epoch=phoneEpoch();
      await requester.withSession(async cell=>{
        if(attempt!==generation||epoch!==phoneEpoch())throw Error('Phone sign-in changed');
        const existing=await cell.read();
        if(existing){if(!await resumePhoneLocked(cell,existing,attempt,epoch))throw Error('Phone session unavailable');return;}
        const grant=await requester.claim(),profile=await requester.exchangeProfile();
        const response=await fetch(API+'/auth/exchange',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{'Content-Type':'application/json'},body:JSON.stringify({code:grant.exchange,verifier:grant.verifier,redirect_uri:REDIRECT,access_window:900,renewal_key:profile.publicKey})});
        if(!response.ok)throw Error('Phone sign-in could not finish. Try restoring this session.');
        const result=JSON.parse(await readBounded(response,4096)),offset=validateAccess(result);
        if(attempt!==generation||epoch!==phoneEpoch())throw Error('Phone sign-in changed');
        if(!validRenewal(result.renewal,result.access))throw Error('Invalid phone session');
        const durable={v:1,key:profile.key,publicKey:profile.publicKey,renewal:result.renewal,clockOffset:offset,epoch};
        if(remember)await cell.write(durable);else{memoryPhoneProfile=durable;await cell.clear();}
        if(attempt!==generation||epoch!==phoneEpoch())throw Error('Phone sign-in changed');
        serverOffset=offset;access=result.access;expires=result.accessExpiresAt;signingKey=profile.key;renewal=result.renewal;phoneSession=true;phoneActiveEpoch=epoch;status='restored';describeSession();
        try{if(remember)localStorage.setItem('otpanda-session-present','yes');}catch{}
        realtime?.nudge();await requester.complete();
      });
    })().finally(()=>phoneClaimFlight=undefined),
    readRules:async()=>{
      if(!await maintainSession(true))throw Error('Sign in required');const attempt=generation,token=access,rows=[],seen=new Set();let cursor='';
      for(let page=0;page<10;page++){
        const result=await boundedRead(API+'/v1/manage/entry/rules'+(cursor?'?cursor='+encodeURIComponent(cursor):''),{method:'GET',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token}},65536);
        if(attempt!==generation||result.response.status!==200)throw Error('Rules unavailable');const j=JSON.parse(result.body);
        if(!Array.isArray(j.rules))throw Error('Rules unavailable');rows.push(...j.rules);
        if(!j.next)return JSON.stringify({rules:rows});
        if(typeof j.next!=='string'||!/^[A-Za-z0-9_-]{1,128}$/.test(j.next)||seen.has(j.next))throw Error('Invalid rule cursor');seen.add(j.next);cursor=j.next;
      }
      throw Error('Too many rules to load safely');
    },
    rulesCapabilities:async()=>{
      if(!await maintainSession(true))throw Error('Sign in required');const attempt=generation,token=access;
      const result=await boundedRead(API+'/v1/manage/rules/capabilities',{method:'GET',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token}},1024);
      if(attempt!==generation||result.response.status!==200)throw Error('Rules capability unavailable');
      JSON.parse(result.body);return result.body;
    },
    deleteRule:async ruleId=>{
      if(typeof ruleId!=='string'||!/^[A-Za-z0-9_-]{1,128}$/.test(ruleId))throw Error('Rule required');
      if(!await maintainSession(true))throw Error('Sign in required');const attempt=generation,token=access;
      const r=await fetch(API+'/v1/manage/entry/rule/delete',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:JSON.stringify({ruleId})});
      if(attempt!==generation||r.status!==200)throw Error('Rule deletion unconfirmed');
    },
    rulePrepare:async target=>JSON.stringify(await rules.prepare(JSON.parse(target))),
    ruleConfirm:()=>rules.confirm(),
    ruleReconcile:()=>rules.reconcile(),
    ruleState:()=>rules?.state??'idle',
    ruleDismiss:()=>rules.dismiss(),
    assignmentPrepare:async target=>{if(!assignment)throw Error('Assignment unavailable');return JSON.stringify(await assignment.prepare(JSON.parse(target)));},
    assignmentConfirm:async()=>{if(!assignment)throw Error('Assignment unavailable');return assignment.confirm();},
    assignmentReconcile:async()=>{if(!assignment)throw Error('Assignment unavailable');return assignment.reconcile();},
    assignmentState:()=>assignment?.state??'unsupported',
    assignmentDismiss:()=>assignment?.dismiss(),
    authPendingAction:()=>authPendingAction,
    authFailure:()=>authFailure,
    status:()=>{if(['sign-in-required','session-paused'].includes(status))dropInvite();return status;},
    realtimeState:()=>realtime?.state()??'unsupported',
    realtimeConnection:()=>realtime?.connection()??Object.freeze({status:'ok',reason:undefined,retrying:false,since:0}),
    realtimeConnectionSubscribe:listener=>{if(typeof listener!=='function')throw Error('Listener required');connectionListeners.add(listener);return()=>{connectionListeners.delete(listener);};},
    realtimeSubscribe:listener=>{if(typeof listener!=='function')throw Error('Listener required');realtimeListeners.add(listener);if(lostShown){try{listener('connection-lost');}catch{}}if(realtime&&realtimeListeners.size===1)realtime.start();return()=>{realtimeListeners.delete(listener);if(realtime&&realtimeListeners.size===0)realtime.stop();};},
    maintain:()=>maintainSession(),
    accessExpiresAt:()=>expires-serverOffset,
    view:()=>view,
    setView:value=>{if(!validView(value))throw Error('View identifier required');view=value;try{sessionStorage.setItem(VIEW_KEY,String(value));}catch{}},
    email:()=>entryEmail,
    // UI-only latch after an explicit sign-in redirect request. No requests or retries.
    waitForAuthNavigation:()=>new Promise((resolve,reject)=>{
      let timer;
      const cleanup=()=>{clearTimeout(timer);globalThis.removeEventListener?.('pageshow',returned);};
      const returned=e=>{if(e.persisted){cleanup();resolve();}};
      globalThis.addEventListener?.('pageshow',returned);
      timer=setTimeout(()=>{cleanup();reject(Error('Sign-in navigation did not finish. Try again.'));},15000);
    }),
    googleStart:async remember=>globalThis.OTPandaSession.start('google',remember),
    // Signed-in connect. Never clears the session or the restore hint. Returns
    // '' once it navigates to Google, otherwise a reason code to show.
    connectGoogle:async()=>{
      const attempt=generation;
      if(!await maintainSession(true)||attempt!==generation)return 'signin';
      const token=serverNow()<expires?access:undefined;if(!token)return 'signin';
      const state=random();
      let r;try{r=await fetch(API+'/v1/manage/google/link/ticket',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:JSON.stringify({state})});}catch{return 'unavailable';}
      let v;try{v=JSON.parse(await readBounded(r,2048));}catch{return 'unavailable';}
      if(attempt!==generation)return 'unavailable';
      if(!r.ok)return r.status===429?'retry':r.status===409&&v?.error==='no_passkey'?'no_passkey':r.status===409&&v?.error==='already_linked'?'already_linked':r.status===401||r.status===403?'signin':'unavailable';
      if(typeof v?.ticket!=='string'||!/^[A-Za-z0-9_-]{43}$/.test(v.ticket))return 'unavailable';
      try{sessionStorage.setItem(LINK_KEY,JSON.stringify({state,route:validRoute(route)&&route!=='demo'&&!route.startsWith('recovery')?route:'settings/account-security',created:Date.now()}));}catch{return 'unavailable';}
      location.assign(API+'/auth/google/link/start?'+new URLSearchParams({ticket:v.ticket}));return '';
    },
    googleLinkResult:()=>{const r=linkResult;linkResult=undefined;return r??'';},
    desktopIntent:()=>readDesktopIntent()?'desktop':'',
    desktopCancel:()=>{dropDesktopIntent();},
    desktopConnect:async()=>{
      if(desktopConnecting)return 'retry';
      const intent=readDesktopIntent();if(!intent)return 'expired';
      desktopConnecting=true;
      try{
        const attempt=generation;
        if(!await maintainSession(true)||attempt!==generation)return 'signin';
        const token=serverNow()<expires?access:undefined;if(!token)return 'signin';
        let r;try{r=await fetch(API+'/auth/desktop/begin',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:JSON.stringify({...intent,confirm:true})});}catch{return 'unavailable';}
        let v;try{v=JSON.parse(await readBounded(r,4096));}catch{return 'unavailable';}
        if(attempt!==generation||JSON.stringify(readDesktopIntent())!==JSON.stringify(intent))return 'unavailable';
        if(!r.ok){if([401,403,409].includes(r.status)){dropDesktopIntent();return r.status===409?'restart':'signin';}return r.status===429?'retry':'unavailable';}
        const target=globalThis.OTPandaDesktopIntent.validReturn(v?.redirect,intent.state,intent.redirect_uri);
        if(!target){dropDesktopIntent();return 'unavailable';}
        dropDesktopIntent();location.assign(target);return '';
      }finally{desktopConnecting=false;}
    },
    // Extension handoff, confirmation side. extensionIntent is '' or the redirect key. Only extensionConnect (the
    // Connect click) calls begin. Returns '' once it navigates, otherwise a reason code.
    extensionIntent:()=>readExtIntent()?.redirect??'',
    extensionCancel:()=>{dropExtIntent();},
    extensionConnect:async()=>{
      const intent=readExtIntent();if(!intent)return 'expired';
      const attempt=generation;
      if(!await maintainSession(true)||attempt!==generation)return 'signin';
      const token=serverNow()<expires?access:undefined;if(!token)return 'signin';
      let r;try{r=await fetch(API+'/auth/extension/begin',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:JSON.stringify({challenge:intent.challenge,confirm:true,redirect:intent.redirect,state:intent.state})});}catch{return 'unavailable';}
      let v;try{v=JSON.parse(await readBounded(r,4096));}catch{return 'unavailable';}
      if(attempt!==generation)return 'unavailable';
      if(!r.ok){if([401,403,409].includes(r.status)){dropHandoffIntents();return r.status===409?'restart':'signin';}return r.status===429?'retry':r.status===401||r.status===403?'signin':'unavailable';}
      const target=globalThis.OTPandaExtensionIntent.validReturn(v?.redirect,intent.state,intent.redirect);
      if(!target){dropExtIntent();return 'unavailable';}
      dropExtIntent();location.assign(target);return '';
    },
    signupEmail:async(email,proof='')=>{
      if(location.origin+location.pathname!==REDIRECT||location.search||typeof email!=='string'||email.length>254||typeof proof!=='string'||(proof&&!/^otpda_[A-Za-z0-9_-]{55}$/.test(proof)&&! /^[A-HJ-NP-Z2-9]{8}$/i.test(proof.replaceAll(' ','').replaceAll('-',''))))throw Error('Valid signup details required');
      const carry=sharingEnabled&&route==='invite'?inviteToken:null;clear();if(carry){inviteToken=carry;stashInvite(carry);}const attempt=generation,verifier=random(),state=random(),challenge=encode(new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(verifier))));if(attempt!==generation)return;
      sessionStorage.setItem(KEY,JSON.stringify({verifier,state,...(route&&route!=='invite'?{route}:{}),...(carry?{inviteContinuation:true,inviteAuto:true}:{}),created:Date.now(),email}));
      const u=new URL(API+'/auth/signup/app');u.search=new URLSearchParams({challenge,state,redirect_uri:REDIRECT});const report=platformReport();u.hash=new URLSearchParams({action:proof?'begin':'email',email,...(proof?{email_token:proof}:{}), ...(report?{platform:JSON.stringify(report)}:{})});location.assign(u.href);
    },
    access:()=>{if(phoneLoggingOut)return undefined;if(access!==undefined&&serverNow()>=expires){status='session-paused';return undefined;}return access;},
    clear:()=>{clearPhoneProfile();if(access)dropHandoffIntents();showRoute('codes',true);resetReadRestore();forgetView();forgetProfile();try{localStorage.removeItem('otpanda-session-present');}catch{}clear();status='idle';try{sessionStorage.removeItem(KEY);}catch{}},
    logout:()=>{if(phoneSession)void finishPhoneLogout();else ordinaryLogout();},
    logoutAndWait:()=>finishPhoneLogout(),
    read:async path=>{
      if(!['/v1/manage/account','/v1/manage/session','/v1/manage/session?view=cache-v1','/v1/manage/entries','/v1/manage/active-codes','/v1/manage/sources','/v1/manage/unassigned','/v1/manage/unassigned-context'].includes(path)&&!validVersionsPath(path))throw Error('Read path required');
      if(!await maintainSession(true))return {status:access||status==='restoring'||status==='session-paused'?503:401,body:'{}'};
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token)return {status:401,body:'{}'};
      const result=await boundedRead(API+path,{method:'GET',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token}},524288);const r=result.response,body=result.body;
      if(attempt!==generation)return {status:401,body:'{}'};
      if(r.status===401){await restoreAfterUnauthorized();return {status:503,body:'{}'};}
      if(inviteToken&&path==='/v1/manage/session?view=cache-v1'&&r.status===200){
        try{const v=JSON.parse(body),id=v.ownerId+'\n'+v.sessionId;if(typeof v.ownerId!=='string'||typeof v.sessionId!=='string')dropInvite();else if(inviteIdentity!==undefined&&inviteIdentity!==id)dropInvite();else{inviteIdentity=id;inviteBound=generation;}}catch{dropInvite();}
      }
      const raw=r.headers?.get('Retry-After');
      let retryAfterSeconds=null;
      if(raw){
        const seconds=/^\d+$/.test(raw.trim())?Number(raw):Math.ceil((Date.parse(raw)-Date.now())/1000);
        if(Number.isSafeInteger(seconds)&&seconds>=0)retryAfterSeconds=seconds;
      }
      return {status:r.status,body,retryAfterSeconds};
    },
    organize:async(method,body='')=>{
      if(!['GET','PUT'].includes(method)||typeof body!=='string'||new TextEncoder().encode(body).byteLength>131072||(method==='GET'&&body))throw Error('Organization request required');
      if(!await maintainSession(true))return {status:access||status==='restoring'||status==='session-paused'?503:401,body:'{}'};
      const attempt=generation,token=serverNow()<expires?access:undefined;
      if(!token)return {status:401,body:'{}'};
      const r=await fetch(API+'/v1/manage/organization',{method,credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,...(method==='PUT'?{'Content-Type':'application/json'}:{})},...(method==='PUT'?{body}:{})});
      const text=await readBounded(r,524288);if(attempt!==generation)return {status:401,body:'{}'};
      if(r.status===401){await restoreAfterUnauthorized();return {status:503,body:'{}'};}return {status:r.status,body:text};
    },
    copied:async(entryId,createdAt)=>{
      if(typeof entryId!=='string'||!entryId||entryId.length>256||!Number.isSafeInteger(createdAt))throw Error('Copy receipt required');
      if(!await maintainSession(true))return {status:access||status==='restoring'||status==='session-paused'?503:401,body:'{}'};
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token)return {status:401,body:'{}'};
      const receiptId=random();
      const r=await fetch(API+'/v1/manage/organization-copy',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:JSON.stringify({entryId,receiptId,createdAt})});
      const body=await readBounded(r,4096);if(attempt!==generation)return {status:401,body:'{}'};
      if(r.status===401){await restoreAfterUnauthorized();return {status:503,body:'{}'};}return {status:r.status,body};
    },
    sharingAvailable:()=>sharingEnabled,
    sharingEpoch:()=>generation,
    sharingPost:async(path,bodyJson,epoch)=>{
      const paths=['/v1/manage/machine/entries/list', '/v1/manage/machine/profile/create', '/v1/manage/machine/profile/revoke', '/v1/manage/machine/profiles/list', '/v1/manage/machine/token/create', '/v1/manage/machine/token/revoke', '/v1/manage/sharing/share-by-email', '/v1/manage/sharing/contacts/list', '/v1/manage/sharing/contacts/remove', '/v1/manage/sharing/grant/create', '/v1/manage/sharing/grant/revoke', '/v1/manage/sharing/grant/update', '/v1/manage/sharing/invite/create', '/v1/manage/sharing/invite/list', '/v1/manage/sharing/invite/revoke'];
      if(!sharingEnabled||!paths.includes(path)||typeof bodyJson!=='string'||new TextEncoder().encode(bodyJson).byteLength>4096)throw Error('Sharing request required');
      const value=JSON.parse(bodyJson);if(!value||typeof value!=='object'||Array.isArray(value))throw Error('Sharing request required');
      const attempt=generation;if(epoch!==attempt)return {status:503,body:'{}'};
      if(!await maintainSession(true)||attempt!==generation)return {status:503,body:'{}'};
      const bearer=serverNow()<expires?access:undefined;if(!bearer)return {status:401,body:'{}'};
      let result;try{result=await boundedRead(API+path,{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+bearer,'Content-Type':'application/json'},body:bodyJson},65536);}catch{return {status:503,body:'{}'};}
      if(attempt!==generation)return {status:503,body:'{}'};
      if(result.response.status===401){await restoreAfterUnauthorized();return {status:503,body:'{}'};}
      return {status:result.response.status,body:result.body};
    },
    inviteOpen:token=>{if(!sharingEnabled||typeof token!=='string'||!/^[A-Za-z0-9_-]{32,512}$/.test(token))return false;dropInvite();inviteToken=token;stashInvite(token);if(access)inviteBound=generation;showRoute('invite');return true;},
    inviteAutoAccept:()=>{const yes=Boolean(inviteAutomatic&&inviteToken&&status==='restored');if(yes)inviteAutomatic=false;return yes;},
    invitePending:()=>{
      if(!sharingEnabled)return false;
      if(status==='sign-in-required'||status==='session-paused'){dropInvite();return false;}
      if(inviteToken&&status==='restored'){if(inviteBound===undefined)inviteBound=generation;else if(inviteBound!==generation)dropInvite();}
      return Boolean(inviteToken);
    },
    inviteDismiss:()=>{dropInvite();},
    inviteAccept:async()=>{
      if(!sharingEnabled||!inviteToken||status!=='restored'||(inviteBound!==undefined&&inviteBound!==generation)) {dropInvite();return {status:404,body:'{}'};}
      const secret=inviteToken,attempt=generation;dropInvite(); // consumed before any await or send
      if(!await maintainSession(true)||attempt!==generation)return {status:503,body:'{}'};
      const bearer=serverNow()<expires?access:undefined;if(!bearer)return {status:401,body:'{}'};
      let result;
      try{result=await boundedRead(API+'/v1/manage/sharing/invite/accept',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+bearer,'Content-Type':'application/json'},body:JSON.stringify({token:secret})},4096);}catch{return {status:503,body:'{}'};}
      const r=result.response,body=result.body;if(attempt!==generation)return {status:503,body:'{}'};
      if(r.status===401){await restoreAfterUnauthorized();return {status:503,body:'{}'};}
      return {status:r.status,body};
    },
    entryEdit:async(kind,entryId,value,clear)=>{
      // Exact-field, bearer-only. Never retried: the server may have committed.
      if(!['rename','account','delete','remove'].includes(kind)||typeof entryId!=='string'||!entryId||entryId.length>256||typeof value!=='string')throw Error('Entry change required');
      if(['delete','remove'].includes(kind)&&(!/^[A-Za-z0-9_-]{1,128}$/.test(entryId)||value!==''))throw Error('Entry change required');
      const label=value.trim();
      if(kind==='rename'&&(!label||label.length>120))throw Error('Entry change required');
      if(kind==='account'&&!clear&&(!label||label.length>120))throw Error('Entry change required');
      if(!await maintainSession(true))throw Error('Not confirmed');
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token)throw Error('Not confirmed');
      const body=['delete','remove'].includes(kind)?{entryId}:kind==='rename'?{entryId,label}:{entryId,accountName:clear?null:label};
      const r=await fetch(API+'/v1/manage/entry/'+kind,{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:JSON.stringify(body)});
      const text=await readBounded(r,1024);if(attempt!==generation)throw Error('Not confirmed');
      if(r.status===401){await restoreAfterUnauthorized();throw Error('Not confirmed');}
      let ok=false;try{ok=r.status===200&&JSON.parse(text)?.ok===true;}catch{}
      if(!ok)throw Error('Not confirmed');return 'ok';
    },
    // Recently deleted: the owner's 48-hour bin, and the restore that puts an
    // entry back. Both bearer-only and never retried; a read returns the raw JSON
    // so the caller decides what a malformed body means.
    entryBin:async()=>{
      if(!await maintainSession(true))throw Error('Not available');
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token)throw Error('Not available');
      const r=await fetch(API+'/v1/manage/entry/bin',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:'{}'});
      const text=await readBounded(r,524288);if(attempt!==generation)throw Error('Not available');
      if(r.status===401){await restoreAfterUnauthorized();throw Error('Not available');}
      if(r.status!==200)throw Error('Not available');
      return text;
    },
    entryRestore:async entryId=>{
      if(typeof entryId!=='string'||!/^[A-Za-z0-9_-]{1,128}$/.test(entryId))throw Error('Entry change required');
      if(!await maintainSession(true))throw Error('Not confirmed');
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token)throw Error('Not confirmed');
      const r=await fetch(API+'/v1/manage/entry/restore',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:JSON.stringify({entryId})});
      const text=await readBounded(r,1024);if(attempt!==generation)throw Error('Not confirmed');
      if(r.status===401){await restoreAfterUnauthorized();throw Error('Not confirmed');}
      let ok=false;try{ok=r.status===200&&JSON.parse(text)?.ok===true;}catch{}
      if(!ok)throw Error('Not confirmed');return 'ok';
    },
    pendingLabel:()=>protectionPending?protectionNumber:'',
    // Waiting-browser completion. With a WebSocket the requester holds ONE content-free socket to its own per-attempt hub room
    // (ticket from the pending token, one use, closes by the attempt deadline) and re-reads status only on open, on a 'changed' hint, on close
    // and on becoming visible: no periodic polling while connected. While not connected the ONLY reads are the reconnect attempts, on an
    // exponential backoff (1 s doubling to 30 s, jittered, a socket that closes within 10 s of opening counts as a failure). Without a
    // WebSocket (or when the route is absent) the same backoff loop is the whole mechanism. The 30 s poll below is kept only for environments
    // with no WebSocket at all.
    protectionWatch:listener=>{
      if(typeof listener!=='function')throw Error('Listener required');
      const p=protectionPending,attempt=generation;let expiry,stopped=false,approvedSeen=false;
      if(!p)return()=>{};
      const live=()=>!stopped&&attempt===generation&&protectionPending===p;
      const emit=reason=>{if(live()){try{listener(reason);}catch{}}};
      const MIN_GAP=10000;let polls=0,visibleReads=0,delay=30000,pollTimer,polling=false,lastRead=0,approvedDelay=5000,again=false,socket,opened=0,failures=0,reconnectTimer;
      const useSocket=typeof globalThis.WebSocket==='function';
      const hidden=()=>globalThis.document?.hidden===true;
      const schedule=()=>{
        clearTimeout(pollTimer);if(!live()||hidden())return;
        if(useSocket&&!approvedSeen)return;// the socket (and its backoff reconnects) own the reads
        if(approvedSeen){pollTimer=setTimeout(()=>{emit('changed');approvedDelay=Math.min(30000,approvedDelay*2);schedule();},Math.round(approvedDelay*(0.8+0.4*Math.random())));return;}
        pollTimer=setTimeout(()=>poll(false),Math.round(delay*(0.8+0.4*Math.random())));
      };
      const poll=async(visible,force)=>{
        if(!live()||hidden()||approvedSeen)return;
        // A hint that arrives while a read is in flight must not be lost: run one more read when this one ends.
        if(polling){if(force)again=true;return;}
        if(visible&&!force&&Date.now()-lastRead<MIN_GAP){schedule();return;}
        polling=true;lastRead=Date.now();
        try{
          if(visible)visibleReads++;else polls++;
          const r=await fetch(API+'/auth/google/protection/status',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{'Content-Type':'application/json','X-OTPanda-Pending':p.token},body:'{}'});
          if(!live())return;
          if(r.status===403)return end();
          if(!r.ok){delay=Math.min(120000,delay*2);return;}
          const v=JSON.parse(await readBounded(r,16384));
          if(typeof v?.number==='string'&&/^[1-9][0-9]$/.test(v.number)&&live()&&protectionNumber!==v.number){protectionNumber=v.number;emit('changed');}
          if(v?.status==='approved'){approvedSeen=true;emit('changed');return;}
          delay=30000;
        }catch{delay=Math.min(120000,delay*2);}
        finally{polling=false;schedule();if(again){again=false;void poll(true,true);}}
      };
      const reconnect=()=>{
        if(!live()||approvedSeen||!useSocket)return;clearTimeout(reconnectTimer);
        reconnectTimer=setTimeout(()=>{void connect();},Math.round(Math.min(30000,1000*2**Math.min(Math.max(failures-1,0),5))*(0.8+0.4*Math.random())));
      };
      const connect=async()=>{
        if(!live()||approvedSeen||socket)return;
        try{
          const r=await fetch(API+'/auth/google/protection/wait-ticket',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{'Content-Type':'application/json','X-OTPanda-Pending':p.token},body:'{}'});
          if(!live())return;
          // 403: the server mints only while the attempt is waiting, so this may be a race with approval. Read the status (its own 403 is the terminal answer); no reconnect.
          if(r.status===403){failures++;await poll(true,true);if(live()&&!approvedSeen&&!socket)reconnect();return;}
          if(!r.ok)throw Error('ticket');
          const t=JSON.parse(await readBounded(r,4096));
          if(typeof t?.ticket!=='string'||!/^pw1\.[A-Za-z0-9_-]{16}\.[A-Za-z0-9_-]{43}$/.test(t.ticket))throw Error('ticket');
          if(!live()||approvedSeen)return;
          const ws=new globalThis.WebSocket(API.replace('https:','wss:')+'/auth/google/protection/wait',['otpanda.v1',t.ticket]);
          socket=ws;
          ws.onopen=()=>{if(socket!==ws)return;opened=Date.now();void poll(true,true);};
          ws.onmessage=e=>{if(socket===ws&&e.data==='{"v":1,"t":"changed"}')void poll(true,true);};
          ws.onclose=()=>{if(socket!==ws)return;socket=undefined;failures=opened&&Date.now()-opened>=10000?0:failures+1;opened=0;if(live()&&!approvedSeen){void poll(true,true);reconnect();}};
          ws.onerror=()=>{};
        }catch{
          failures++;void poll(true,true);reconnect();
        }
      };
      const onVisible=()=>{if(hidden()||!live())return;if(approvedSeen){emit('changed');schedule();return;}poll(true);};
      globalThis.document?.addEventListener?.('visibilitychange',onVisible);
      const stop=()=>{watchers.delete(stop);stopped=true;clearTimeout(expiry);clearTimeout(pollTimer);clearTimeout(reconnectTimer);const ws=socket;socket=undefined;try{ws?.close();}catch{}globalThis.document?.removeEventListener?.('visibilitychange',onVisible);};
      const end=()=>{emit('closed');stop();};
      watchers.add(stop);expiry=setTimeout(end,Math.max(0,p.expiresAt-Date.now()));
      poll(true);if(useSocket)void connect();
      stop.stats=()=>({scheduledReads:polls,visibilityReads:visibleReads});
      return stop;
    },
    // Single flight per pending: a second 'check' while one is running shares its result (so a nudge during an in-flight read or completion can never start a
    // second completion form or navigation); a passkey request waits for the running one first. After approval has started the one navigation, later
    // checks for the same attempt just report 'approved'. Transient trouble (network, 429, 5xx) on a 'check' returns 'retry' and changes nothing; a definitive
    // refusal (403 restart, expired, canceled, consumed) throws so the person sees it promptly.
    protectionContinue:async action=>{
      if(!['passkey','check'].includes(action))throw Error('Start sign-in again.');
      // Completion already started for this attempt: stay quiet while that navigation is fresh; if the page is somehow still here after 45s the
      // check below re-reads status and navigates again. The complete GET only issues the CSRF cookie; the single-use consumption is the POST, so a repeated
      // GET can never consume twice.
      if(protectionDone?.attempt===generation&&action==='check'&&(Date.now()-protectionDone.at<45000||protectionDone.navigations>=2))return 'approved';
      if(protectionFlight){if(action==='check')return protectionFlight;try{await protectionFlight;}catch{}}
      const p=protectionPending,attempt=generation;if(!p||p.expiresAt<=Date.now())throw Error('Start sign-in again.');
      const run=(async()=>{
        const post=async(path,value)=>{const r=await fetch(API+'/auth/google/protection/'+path,{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{'Content-Type':'application/json','X-OTPanda-Pending':p.token},body:JSON.stringify(value)});if(attempt!==generation)throw Object.assign(Error('cancelled'),{cancelled:true});if(!r.ok)throw Object.assign(Error('Verification expired. Start sign-in again.'),{status:r.status});let v;try{v=JSON.parse(await readBounded(r,16384));}catch{throw Object.assign(Error('Could not check just now.'),{transient:true});}return v;};
        try{
          if(action==='passkey'){const c=await post('begin',{}),response=await assertion(c);if(attempt!==generation)return;await post('verify',{token:c.token,response});}
          const value=await post('status',{});if(value.status==='waiting')return 'waiting';if(value.status!=='approved')throw Error('Verification expired.');if(attempt!==generation)return 'cancelled';sessionStorage.setItem(KEY,JSON.stringify({...p.saved,created:Date.now()}));protectionDone={attempt,at:Date.now(),navigations:(protectionDone?.attempt===attempt?protectionDone.navigations:0)+1};location.assign(API+'/auth/google/protection/complete#'+new URLSearchParams({token:p.token}));return 'approved';
        }catch(e){
          if(e?.cancelled)return 'cancelled';
          if(action==='check'&&e?.status===403&&protectionDone?.attempt===attempt)return 'approved';
          // 'check' only: definitive refusals (403, bad status above) throw; anything else is transient.
          if(action==='check'&&(e?.transient||(e?.status===undefined&&e?.message!=='Verification expired.'&&e?.message!=='Verification expired. Start sign-in again.')||e?.status===429||e?.status>=500))return 'retry';
          throw e;
        }
      })();
      protectionFlight=run;
      try{return await run;}finally{if(protectionFlight===run)protectionFlight=undefined;}
    },
    security:async(action,enabled=false,pendingId='')=>{
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token||!['status','toggle','approve','deny','request-change','approve-change','consume-change'].includes(action))throw Error('Sign in again.');
      const post=async(path,value)=>{const r=await fetch(API+'/v1/manage/security/'+path,{method:path==='status'?'GET':'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,...(path==='status'?{}:{'Content-Type':'application/json'})},...(path==='status'?{}:{body:JSON.stringify(value)})});const text=await readBounded(r,16384);if(!r.ok)throw Object.assign(Error('Security update did not finish. Try again.'),{status:r.status});const v=JSON.parse(text);if(attempt!==generation)throw Error('Security update did not finish. Try again.');return v;};
      // Only these statuses retire the ceremony for good; 401, 408, 429, 5xx and
      // lost answers keep the stash for the next status read.
      const finalRefusal=s=>[400,403,404,409,410,422].includes(s);
      // The finish body is stashed once the assertion exists and kept until the
      // server answers definitively: the ceremony is one-use, lives 120 s and is
      // bound to this session's user (otpanda-api src/passkey-service.js:7,52,
      // 60-62,88 and src/extra-verification-http.js:21,24). A refused finish
      // (4xx) is final, so the stash is dropped; a lost answer, a 5xx or a
      // recycled page keeps it so the next status read completes the change
      // instead of falling back to a silent OFF. A stale or foreign stash is
      // dropped unread: past 120 s the server has already expired the ceremony,
      // and sign-out clears it (clear()).
      const stashToggle=v=>{try{if(v)sessionStorage.setItem(TOGGLE_KEY,JSON.stringify(v));else sessionStorage.removeItem(TOGGLE_KEY);}catch{}};
      const stashedToggle=()=>{try{const v=JSON.parse(sessionStorage.getItem(TOGGLE_KEY)??'null'),b=v?.body;if(!Number.isSafeInteger(v?.created)||Date.now()-v.created>=120000)return null;return b&&typeof b.token==='string'&&typeof b.enabled==='boolean'&&typeof b.warningAccepted==='boolean'&&b.response?b:null;}catch{return null;}};
      const finishToggle=async body=>{stashToggle({created:Date.now(),body});try{const v=await post('finish',body);stashToggle(null);return v;}catch(e){if(finalRefusal(e?.status))stashToggle(null);throw e;}};
      // Concurrent status reads share one resume flight, so a stashed finish is
      // posted at most once per page.
      const resumeToggle=()=>{toggleResume??=(async()=>{const body=stashedToggle();if(!body){stashToggle(null);return;}try{await post('finish',body);stashToggle(null);}catch(e){if(finalRefusal(e?.status))stashToggle(null);}})().finally(()=>{toggleResume=undefined;});return toggleResume;};
      if(action==='status'){await resumeToggle();return JSON.stringify(await post('status'));}
      if(action==='request-change')return JSON.stringify(await post(action,{enabled,warningAccepted:true}));
      if(action==='approve-change'||action==='consume-change')return JSON.stringify(await post(action,{changeId:pendingId}));
      if(action==='approve'||action==='deny'){await post(action,{pendingId});return '{}';}
      const value={enabled,warningAccepted:true},c=await post('begin',value),response=await assertion(c);if(attempt!==generation)throw Error('Security update did not finish. Try again.');await finishToggle({...value,token:c.token,response});return '{}';
    },
    // Signed-in client second factor. status returns only rows this session may decide (with 3 choices); approve sends the chosen number; deny sends nothing else.
    clientApproval:async(action,pendingId='',number='')=>{
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token||!['status','approve','deny'].includes(action))throw Error('Sign in again.');
      if(action!=='status'&&(typeof pendingId!=='string'||pendingId.length>128||!pendingId))throw Error('Invalid request.');
      if(action==='approve'&&!/^[1-9][0-9]$/.test(number))throw Error('Pick a number.');
      const r=await fetch(API+'/v1/manage/security/'+action,{method:action==='status'?'GET':'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,...(action==='status'?{}:{'Content-Type':'application/json'})},...(action==='status'?{}:{body:JSON.stringify(action==='approve'?{pendingId,number}:{pendingId})})});
      if(attempt!==generation)throw Error('Sign in again.');
      let v={};try{v=JSON.parse(await readBounded(r,16384));}catch{}
      if(action==='status'){if(!r.ok)throw Error('Could not load requests.');return JSON.stringify({pending:Array.isArray(v.pending)?v.pending:[]});}
      if(action==='approve'&&r.status===403&&v?.status==='denied')return 'denied';
      if(!r.ok)throw Error('Request did not finish.');return action==='approve'?'approved':'denied';
    },
    googleContinue:async(action,proof='')=>{
      if(googlePending?.linkOnly){
        const g=googlePending,attempt=generation;
        if(action==='link-cancel'){googlePending=undefined;await startRestore('cancelled');return;}
        if(action!=='link-only')throw Error('Verify with your passkey or cancel.');
        if(g.expiresAt<=Date.now()){googlePending=undefined;await startRestore('restart');return;}
        const post=async(path,value)=>{const r=await fetch(API+'/auth/google/continue/'+path,{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{'Content-Type':'application/json','X-OTPanda-Continuation':g.token},body:JSON.stringify(value)});const v=JSON.parse(await readBounded(r,16384));if(!r.ok)throw Error('refused');return v;};
        let c,credential;
        const decode=v=>Uint8Array.from(atob(v.replaceAll('-','+').replaceAll('_','/')),x=>x.charCodeAt(0));
        try{
          c=await post('begin',{});const o=c.options;
          if(!/^otpda_[A-Za-z0-9_-]{55}$/.test(c.token)||o?.rpId!=='otpanda.github.io'||o.userVerification!=='required'||!/^[A-Za-z0-9_-]{43}$/.test(o.challenge)||!Array.isArray(o.allowCredentials)||o.allowCredentials.length>20)throw Error('invalid');
          if(attempt!==generation)return;
          try{credential=await navigator.credentials.get({publicKey:{rpId:'otpanda.github.io',challenge:decode(o.challenge),userVerification:'required',timeout:120000,allowCredentials:o.allowCredentials.map(v=>({type:'public-key',id:decode(v.id)}))}});}catch{credential=null;}
        }catch{if(attempt===generation){googlePending=undefined;await startRestore('restart');}return;}
        // Dismissed prompt: keep the pending link so the person can try again or cancel.
        if(!credential||attempt!==generation)throw Error('Account verification cancelled');
        try{
          const done=await post('verify',{ceremony:c.token,emailProof:'',response:{id:credential.id,rawId:encode(new Uint8Array(credential.rawId)),type:credential.type,clientExtensionResults:credential.getClientExtensionResults(),response:{clientDataJSON:encode(new Uint8Array(credential.response.clientDataJSON)),authenticatorData:encode(new Uint8Array(credential.response.authenticatorData)),signature:encode(new Uint8Array(credential.response.signature)),userHandle:credential.response.userHandle?encode(new Uint8Array(credential.response.userHandle)):null}}});
          if(done?.status!=='ok')throw Error('refused');
        }catch{if(attempt===generation){googlePending=undefined;await startRestore('restart');}return;}
        if(attempt!==generation)return;
        googlePending=undefined;await startRestore('connected');return;
      }
      if(action==='link-only'||action==='link-cancel')throw Error('Start Google sign-in again.');
      const g=googlePending,attempt=generation;if(!g||g.expiresAt<=Date.now()||!['email','verify-email','link'].includes(action))throw Error('Start Google sign-in again.');
      const post=async(path,value)=>{const r=await fetch(API+'/auth/google/continue/'+path,{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{'Content-Type':'application/json','X-OTPanda-Continuation':g.token},body:JSON.stringify(value)});const v=JSON.parse(await readBounded(r,16384));if(!r.ok||attempt!==generation)throw Error('Could not verify this account. Start Google sign-in again.');return v;};
      if(action==='email'){await post('email',{});return;}
      let value={ceremony:null,response:null,emailProof:proof};
      if(action==='link'){
        const c=await post('begin',{}),o=c.options;if(!/^otpda_[A-Za-z0-9_-]{55}$/.test(c.token)||o?.rpId!=='otpanda.github.io'||o.userVerification!=='required'||!/^[A-Za-z0-9_-]{43}$/.test(o.challenge)||!Array.isArray(o.allowCredentials)||o.allowCredentials.length>20)throw Error('Invalid sign-in request');
        const decode=v=>Uint8Array.from(atob(v.replaceAll('-','+').replaceAll('_','/')),c=>c.charCodeAt(0)),credential=await navigator.credentials.get({publicKey:{rpId:'otpanda.github.io',challenge:decode(o.challenge),userVerification:'required',timeout:120000,allowCredentials:o.allowCredentials.map(v=>({type:'public-key',id:decode(v.id)}))}});if(!credential||attempt!==generation)throw Error('Account verification cancelled');
        value={ceremony:c.token,emailProof:null,response:{id:credential.id,rawId:encode(new Uint8Array(credential.rawId)),type:credential.type,clientExtensionResults:credential.getClientExtensionResults(),response:{clientDataJSON:encode(new Uint8Array(credential.response.clientDataJSON)),authenticatorData:encode(new Uint8Array(credential.response.authenticatorData)),signature:encode(new Uint8Array(credential.response.signature)),userHandle:credential.response.userHandle?encode(new Uint8Array(credential.response.userHandle)):null}}};
      }
      await post('verify',value);if(attempt!==generation)return;sessionStorage.setItem(KEY,JSON.stringify({...g.saved,created:Date.now()}));googlePending=undefined;location.assign(API+'/auth/google/continue/complete#'+new URLSearchParams({token:g.token}));
    },
    takeGmailResult:async()=>{const r=gmailResult;gmailResult='';return r;},
    gmailSourceStatus:async()=>{
      if(!await maintainSession(true))return {status:401,body:'{}'};
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token)return {status:401,body:'{}'};
      const r=await boundedRead(API+'/v1/manage/gmail-source/status',{method:'GET',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token}},2048);
      if(attempt!==generation)return {status:401,body:'{}'};
      if(r.response.status===404||r.response.status===503)return {status:200,body:JSON.stringify({ready:false,passkeyRequired:false})};
      return {status:r.response.status,body:r.body};
    },
    connectGmail:async()=>{
      if(!await maintainSession(true))throw Error('Sign in again');
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token)throw Error('Sign in again');
      const post=async(suffix,value)=>{const r=await fetch(API+'/v1/manage/gmail-source'+suffix,{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:JSON.stringify(value)});const v=JSON.parse(await readBounded(r,16384));if(!r.ok||attempt!==generation)throw Error('Gmail was not connected');return v;};
      const value={action:'connect',sourceId:''},c=await post('/begin',value),response=await assertion(c);if(attempt!==generation)throw Error('Cancelled');
      const r=await post('',{...value,token:c.token,response});
      if(r.ok!==true||typeof r.authorizationUrl!=='string'||r.authorizationUrl.length>8192)throw Error('Invalid Google authorization');
      const u=new URL(r.authorizationUrl);
      const allowed=['client_id','redirect_uri','response_type','scope','access_type','prompt','include_granted_scopes','state','code_challenge','code_challenge_method'];
      if([...u.searchParams.keys()].some(k=>!allowed.includes(k))||allowed.some(k=>u.searchParams.getAll(k).length!==1)||u.searchParams.get('access_type')!=='offline'||u.searchParams.get('prompt')!=='consent'||u.searchParams.get('include_granted_scopes')!=='false')throw Error('Invalid Google authorization');
      if(u.origin!=='https://accounts.google.com'||u.pathname!=='/o/oauth2/v2/auth'||u.username||u.password||u.hash||!sameScopes(u.searchParams.get('scope'))||u.searchParams.get('redirect_uri')!==API+'/sources/gmail/oauth/callback'||u.searchParams.get('client_id')!=='367143149550-cu61adcdqclntipnl84e096kp35vduvk.apps.googleusercontent.com'||u.searchParams.get('response_type')!=='code'||u.searchParams.get('code_challenge_method')!=='S256'||!/^[0-9a-f]{64}$/.test(u.searchParams.get('state')??'')||!/^[A-Za-z0-9_-]{43}$/.test(u.searchParams.get('code_challenge')??''))throw Error('Invalid Google authorization');
      if(attempt!==generation)throw Error('Cancelled');location.assign(u.href);
    },
    disconnectGmail:async (sourceId,rules='keep')=>{
      if(!['keep','delete'].includes(rules))throw Error('Rule choice required');
      if(typeof sourceId!=='string'||!/^[a-zA-Z0-9_-]{1,128}$/.test(sourceId))throw Error('Source required');
      if(!await maintainSession(true))throw Error('Sign in again');
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token)throw Error('Sign in again');
      const post=async(suffix,value)=>{const r=await fetch(API+'/v1/manage/gmail-source'+suffix,{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:JSON.stringify(value)});const v=JSON.parse(await readBounded(r,16384));if(!r.ok||attempt!==generation)throw Error('Gmail was not disconnected');return v;};
      const value={action:'disconnect',sourceId,rules},c=await post('/begin',value),response=await assertion(c);if(attempt!==generation)throw Error('Cancelled');const r=await post('',{...value,token:c.token,response});
      if(r.disconnected!==true&&!(r.disconnected===false&&r.lifecycleBlocked===true))throw Error('Gmail was not disconnected');
      return JSON.stringify({disconnected:r.disconnected===true,googlePermissionRemains:r.googlePermissionRemains!==false,lifecycleBlocked:r.lifecycleBlocked===true,...(typeof r.artifactsRemoved==='boolean'?{artifactsRemoved:r.artifactsRemoved}:{})});
    },
    addTotp:async(label,account,secret,catalogId)=>{
      if(catalogId!==undefined&&(typeof catalogId!=='string'||!/^[a-z0-9][a-z0-9._-]{0,127}$/.test(catalogId)))throw Error('Invalid authenticator details');
      if(typeof label!=='string'||!label.trim()||label.length>120||typeof account!=='string'||account.length>120||typeof secret!=='string'||secret.length>2048)throw Error('Invalid authenticator details');
      if(!await maintainSession(true))throw Error('Sign in again');
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token)throw Error('Sign in again');
      const post=async(suffix,value)=>{const r=await fetch(API+'/v1/manage/totp'+suffix,{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:JSON.stringify(value)});const v=JSON.parse(await readBounded(r,24576));if(!r.ok||attempt!==generation)throw Error('Authenticator setup did not finish. Check the details and try again.');return v;};
      const value={label,account,secret,...(catalogId===undefined?{}:{catalogId})};try{const result=await post('',value);if(typeof result.entryId!=='string'||result.entryId.length>256)throw Error('Invalid result');return result.entryId;}finally{value.secret='';secret='';}
    },
    totpBatch:async(entriesJson,window,from=0)=>{
      const entries=JSON.parse(entriesJson);if(!Array.isArray(entries)||!entries.length||entries.length>49||new Set(entries).size!==entries.length||entries.some(e=>typeof e!=='string'||!e||e.length>64||/[\x00-\x20\x7f]/.test(e))||!Number.isSafeInteger(window)||window<1||window>600||!Number.isSafeInteger(from)||from<0||from>60)throw Error('Invalid batch request');
      if(!await maintainSession(true))return {status:401,body:'{}'};
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token)return {status:401,body:'{}'};
      const q=new URLSearchParams({window:String(window)});if(from)q.set('from',String(from));for(const e of entries)q.append('entry',e);
      const result=await boundedRead(API+'/v1/manage/totp-codes?'+q,{method:'GET',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token}},131072);if(attempt!==generation)return {status:401,body:'{}'};return {status:result.response.status,body:result.body};
    },
    totpCode:async entryId=>{
      if(typeof entryId!=='string'||!entryId||entryId.length>256)throw Error('Entry required');
      if(!await maintainSession(true))return {status:401,body:'{}'};
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token)return {status:401,body:'{}'};
      const result=await boundedRead(API+'/v1/manage/totp-code?'+new URLSearchParams({entry:entryId}),{method:'GET',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token}},4096);if(attempt!==generation)return {status:401,body:'{}'};return {status:result.response.status,body:result.body};
    },
    importFile:()=>new Promise((resolve,reject)=>{
      const input=document.createElement('input');input.type='file';input.accept='.txt,.json,.csv';
      input.oncancel=()=>resolve(null);
      input.onchange=async()=>{try{const file=input.files?.[0];if(!file)return resolve(null);if(file.size>2097152)throw Error('Import file too large');const bytes=await file.arrayBuffer();resolve(new TextDecoder('utf-8',{fatal:true}).decode(bytes));}catch{reject(Error('Import file unavailable'));}finally{input.value='';}};
      input.click();
    }),
    exportPost:async(path,raw,epoch)=>{
      if(epoch!==generation||status!=='restored'||profileRevoked||!['/v1/manage/totp/export-list','/v1/manage/totp/export-begin','/v1/manage/totp/export-finish'].includes(path)||typeof raw!=='string'||new TextEncoder().encode(raw).length>32768)throw Error('Export unavailable');
      if(path.endsWith('export-list')){let b;try{b=JSON.parse(raw);}catch{throw Error('Invalid export list');}if(!b||Array.isArray(b)||Object.keys(b).some(k=>k!=='after')||('after'in b&&(typeof b.after!=='string'||!/[A-Za-z0-9._-]{1,256}/.test(b.after)||!/^[A-Za-z0-9._-]{1,256}$/.test(b.after))))throw Error('Invalid export list');}
      if(!await maintainSession(true)||epoch!==generation||profileRevoked)throw Error('Export session changed');
      const token=serverNow()<expires?access:undefined;if(!token)throw Error('Export session unavailable');
      const result=await boundedRead(API+path,{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:raw},1048576);
      if(epoch!==generation||status!=='restored'||profileRevoked)throw Error('Export session changed');
      return {status:result.response.status,body:result.body};
    },
    exportDownload:async(name,text,epoch)=>{
      if(epoch!==generation||status!=='restored'||profileRevoked||typeof name!=='string'||!/^otpanda-[A-Za-z0-9._-]{1,100}$/.test(name)||typeof text!=='string'||new TextEncoder().encode(text).length>4194304)throw Error('Export download unavailable');
      const blob=new Blob([text],{type:'application/octet-stream'}),url=URL.createObjectURL(blob),a=document.createElement('a');
      try{a.href=url;a.download=name;document.body.append(a);a.click();return true;}finally{a.remove();setTimeout(()=>URL.revokeObjectURL(url),5000);}
    },
    importEpoch:()=>generation,
    importAvailable:()=>Boolean(importTransport&&importJournal)&&status==='restored'&&!profileRevoked,
    importPost:async(path,raw,epoch)=>{
      if(epoch!==generation||typeof raw!=='string'||new TextEncoder().encode(raw).length>65536)throw Error('Import unavailable');
      const r=await importTransport.post(path,JSON.parse(raw));
      if(epoch!==generation)throw Error('Import session changed');
      return {status:r.status,body:JSON.stringify(r.body)};
    },
    importJournal:async(action,expected='',record='')=>{
      if(!importJournal)throw Error('Import recovery unavailable');
      switch(action){case'notice':return await importJournal.notice(expected,'');case'dismissNotice':return await importJournal.notice(expected,record);case'read':return await importJournal.read();case'claim':return await importJournal.claim(record);case'replace':return await importJournal.replace(expected,record);case'clear':return await importJournal.clear(expected);default:throw Error('Import journal action refused');}
    },
    importProve:async(raw,epoch)=>{
      if(epoch!==generation||status!=='restored'||profileRevoked||!importTransport||typeof raw!=='string'||raw.length>16384)throw Error('Import unavailable');
      const o=JSON.parse(raw);
      if(o?.rpId!=='otpanda.github.io'||o.userVerification!=='required'||!Array.isArray(o.allowCredentials)||o.allowCredentials.length>50||o.allowCredentials.some(v=>v?.type!=='public-key'||typeof v.id!=='string'||!/^[A-Za-z0-9_-]{1,1400}$/.test(v.id))||!Number.isSafeInteger(o.timeout)||o.timeout<1||o.timeout>120000||!/^[A-Za-z0-9_-]{43}$/.test(o.challenge??''))throw Error('Invalid import proof');
      const response=await assertionOptions(o,o.timeout);
      if(epoch!==generation||status!=='restored'||profileRevoked)throw Error('Import session changed');return JSON.stringify(response);
    },
    profileRead:(ownerId,sessionId)=>{
      try{
        if(profileRevoked||status!=='restored'||localStorage.getItem('otpanda-session-present')!=='yes'||typeof ownerId!=='string'||!/^[0-9a-f]{64}$/.test(sessionId))return '';
        const raw=localStorage.getItem(PROFILE_KEY);if(raw===null)return '';
        const v=raw.length<=4096?JSON.parse(raw):null,keys=v&&typeof v==='object'?Object.keys(v).sort().join(','):'';
        if(!['email,ownerId,savedAt,sessionId','email,ownerId,picture,savedAt,sessionId','email,name,ownerId,savedAt,sessionId','email,name,ownerId,picture,savedAt,sessionId'].includes(keys)||v.ownerId!==ownerId||v.sessionId!==sessionId||typeof v.email!=='string'||!v.email||v.email.length>254||!Number.isSafeInteger(v.savedAt)||(v.picture!==undefined&&(typeof v.picture!=='string'||v.picture.length>2048))||(v.name!==undefined&&(typeof v.name!=='string'||!v.name||v.name.length>100))){forgetProfile();return '';}
        return JSON.stringify({email:v.email,...(v.picture===undefined?{}:{picture:v.picture}),...(v.name===undefined?{}:{name:v.name}),savedAt:v.savedAt});
      }catch{forgetProfile();return '';}
    },
    profileWrite:(ownerId,sessionId,email,picture,name)=>{
      try{
        // A late response after sign-out finds the flag gone and writes nothing.
        if(profileRevoked||status!=='restored'||localStorage.getItem('otpanda-session-present')!=='yes')return;
        if(typeof ownerId!=='string'||!ownerId||ownerId.length>256||!/^[0-9a-f]{64}$/.test(sessionId)||typeof email!=='string'||!email||email.length>254||/[\u0000-\u001f\u007f]/.test(email))return;
        let pic;if(typeof picture==='string'&&picture.length<=2048){try{const u=new URL(picture);if(u.protocol==='https:'&&!u.username&&!u.password&&(u.hostname==='googleusercontent.com'||u.hostname.endsWith('.googleusercontent.com')))pic=picture;}catch{}}
        let nm;if(typeof name==='string'){const v=name.normalize('NFC').trim();if(v&&v.length<=100&&!/[\u0000-\u001f\u007f-\u009f\u2028\u2029\u202a-\u202e\u2066-\u2069]/.test(v))nm=v;}
        localStorage.setItem(PROFILE_KEY,JSON.stringify({ownerId,sessionId,email,...(pic===undefined?{}:{picture:pic}),...(nm===undefined?{}:{name:nm}),savedAt:Date.now()}));
      }catch{}
    },
    profileClear:forgetProfile,
    profileRevoked:()=>profileRevoked,
    onProfileRevoked:f=>{if(typeof f!=='function')return;revokeListeners.add(f);},
    addPasskey:async()=>{
      const attempt=generation,token=serverNow()<expires?access:undefined;if(!token)throw Error('Sign in again.');
      const post=async(step,value,grant)=>{const r=await fetch(API+'/v1/manage/passkey/add/'+step,{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json',...(grant?{'X-OTPanda-Enrollment':grant}:{})},body:JSON.stringify(value)});const v=JSON.parse(await readBounded(r,24576));if(!r.ok||attempt!==generation)throw Error('Passkey setup could not finish. Start again.');return v;};
      const verification=await post('verify-begin',{}),response=await assertion(verification);if(attempt!==generation)throw Error('Cancelled');const grant=await post('verify-finish',{token:verification.token,response});if(!/^otpda_[A-Za-z0-9_-]{55}$/.test(grant.token)||!Number.isSafeInteger(grant.expiresAt)||grant.expiresAt<=Date.now()||grant.expiresAt>Date.now()+120000)throw Error('Invalid authorization');
      const c=await post('register-begin',{},grant.token),o=c.options,decode=v=>Uint8Array.from(atob(v.replaceAll('-','+').replaceAll('_','/')),c=>c.charCodeAt(0));
      if(!/^otpda_[A-Za-z0-9_-]{55}$/.test(c.token)||o?.rp?.id!=='otpanda.github.io'||o.rp.name!=='OTPanda'||!/^[A-Za-z0-9_-]{43}$/.test(o.challenge)||!Number.isSafeInteger(c.expiresAt)||c.expiresAt<=Date.now()||c.expiresAt>Date.now()+CHALLENGE_MAX_AHEAD||o.authenticatorSelection?.userVerification!=='required'||!Array.isArray(o.excludeCredentials)||o.excludeCredentials.length>10||o.excludeCredentials.some(v=>v.type!=='public-key'||typeof v.id!=='string'||!/^[A-Za-z0-9_-]{1,1400}$/.test(v.id)))throw Error('Invalid passkey setup');
      const credential=await navigator.credentials.create({publicKey:{rp:o.rp,user:{...o.user,id:decode(o.user.id)},challenge:decode(o.challenge),pubKeyCredParams:[{type:'public-key',alg:-7},{type:'public-key',alg:-257}],timeout:Math.min(120000,c.expiresAt-Date.now()),attestation:'none',authenticatorSelection:{residentKey:'required',userVerification:'required'},excludeCredentials:o.excludeCredentials.map(v=>({type:'public-key',id:decode(v.id)}))}});if(attempt!==generation||!credential||credential.type!=='public-key')throw Error('Cancelled');
      await post('register-finish',{token:c.token,response:{id:credential.id,rawId:encode(new Uint8Array(credential.rawId)),type:credential.type,clientExtensionResults:credential.getClientExtensionResults(),response:{clientDataJSON:encode(new Uint8Array(credential.response.clientDataJSON)),attestationObject:encode(new Uint8Array(credential.response.attestationObject)),transports:credential.response.getTransports?.()??[]}}},grant.token);
    },
    firstPasskeyAvailable:()=>Boolean(enrollment&&serverNow()<expires),
    firstPasskey:async()=>{
      const attempt=generation,grant=enrollment,token=serverNow()<expires?access:undefined;if(!grant||!token)throw Error('Sign in with Google again to add your first passkey.');
      const post=async(path,value)=>{const r=await fetch(API+'/v1/manage/first-passkey/'+path,{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json','X-OTPanda-Enrollment':grant},body:JSON.stringify(value)});const v=JSON.parse(await readBounded(r,16384));if(!r.ok||attempt!==generation)throw Error('Sign in with Google again to add your first passkey.');return v;};
      const c=await post('begin',{}),o=c.options,decode=v=>Uint8Array.from(atob(v.replaceAll('-','+').replaceAll('_','/')),c=>c.charCodeAt(0));
      if(!/^otpda_[A-Za-z0-9_-]{55}$/.test(c.token)||o?.rp?.id!=='otpanda.github.io'||o.rp.name!=='OTPanda'||!/^[A-Za-z0-9_-]{43}$/.test(o.challenge)||!Number.isSafeInteger(c.expiresAt)||c.expiresAt<=Date.now()||c.expiresAt>Date.now()+CHALLENGE_MAX_AHEAD||o.authenticatorSelection?.userVerification!=='required'||!Array.isArray(o.excludeCredentials)||o.excludeCredentials.length)throw Error('Invalid passkey setup');
      const credential=await navigator.credentials.create({publicKey:{rp:o.rp,user:{...o.user,id:decode(o.user.id)},challenge:decode(o.challenge),pubKeyCredParams:[{type:'public-key',alg:-7},{type:'public-key',alg:-257}],timeout:Math.min(120000,c.expiresAt-Date.now()),attestation:'none',authenticatorSelection:{residentKey:'required',userVerification:'required'},excludeCredentials:[]}});
      if(attempt!==generation||!credential||credential.type!=='public-key')throw Error('Passkey setup cancelled');
      const response={id:credential.id,rawId:encode(new Uint8Array(credential.rawId)),type:credential.type,clientExtensionResults:credential.getClientExtensionResults(),response:{clientDataJSON:encode(new Uint8Array(credential.response.clientDataJSON)),attestationObject:encode(new Uint8Array(credential.response.attestationObject)),transports:credential.response.getTransports?.()??[]}};
      enrollment=undefined;await post('finish',{token:c.token,response});
    },
    passkey:async(automatic=false)=>{
      authFailure='';const pending=loginPending;if(!pending||!['passkey-ready','signup-ready'].includes(status))throw Error('Start sign-in again');
      loginPending=undefined;const attempt=++generation;let credentialReceived=false,failure='passkey-not-completed';status='authenticating';
      try{
        if(pending.ceremony.expiresAt<=Date.now()||Date.now()-pending.saved.created>(pending.registration?900000:300000))throw Error();
        const decode=v=>Uint8Array.from(atob(v.replaceAll('-','+').replaceAll('_','/')),c=>c.charCodeAt(0));
        const o=pending.ceremony.options,c=pending.registration?await navigator.credentials.create({publicKey:{rp:o.rp,user:{...o.user,id:decode(o.user.id)},challenge:decode(o.challenge),pubKeyCredParams:o.pubKeyCredParams,timeout:Math.min(120000,pending.ceremony.expiresAt-Date.now()),attestation:'none',authenticatorSelection:{residentKey:'required',userVerification:'required'},excludeCredentials:[],extensions:{credProps:true}}}):await navigator.credentials.get({publicKey:{rpId:'otpanda.github.io',challenge:decode(o.challenge),timeout:Math.min(120000,pending.ceremony.expiresAt-Date.now()),userVerification:'required'}});
        if(attempt!==generation)return;
        if(!c||c.type!=='public-key')throw Error();credentialReceived=true;
        const response={id:c.id,rawId:encode(new Uint8Array(c.rawId)),type:c.type,clientExtensionResults:c.getClientExtensionResults(),response:pending.registration?{clientDataJSON:encode(new Uint8Array(c.response.clientDataJSON)),attestationObject:encode(new Uint8Array(c.response.attestationObject)),transports:typeof c.response.getTransports==='function'?c.response.getTransports():[]}:{clientDataJSON:encode(new Uint8Array(c.response.clientDataJSON)),authenticatorData:encode(new Uint8Array(c.response.authenticatorData)),signature:encode(new Uint8Array(c.response.signature)),userHandle:c.response.userHandle?encode(new Uint8Array(c.response.userHandle)):null}};
        failure='verification-unavailable';
        const r=await fetch(API+(pending.registration?'/auth/signup/verify':'/auth/login/verify'),{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{'Content-Type':'application/json'},body:JSON.stringify({token:pending.ceremony.token,response})});if(!r.ok){failure=r.status===429?'rate-limited':r.status>=500?'service-unavailable':'verification-rejected';throw Error();}failure='invalid-response';const text=await readBounded(r,2048);const result=JSON.parse(text);
        if(Object.keys(result).sort().join(',')!=='expiresAt,handoff'||!/^otpda_[A-Za-z0-9_-]{55}$/.test(result.handoff)||!Number.isSafeInteger(result.expiresAt)||result.expiresAt<=Date.now()||result.expiresAt>Date.now()+60000)throw Error();
        if(attempt!==generation)return;
        sessionStorage.setItem(KEY,JSON.stringify({...pending.saved,created:Date.now()}));status='completing';location.assign(API+'/auth/login/complete#'+new URLSearchParams({handoff:result.handoff}));
      }catch{if(attempt===generation){if(automatic&&!credentialReceived&&!pending.registration&&pending.ceremony.expiresAt>Date.now()){loginPending=pending;status='passkey-ready';}else{clear();authFailure=failure;status=pending.registration?'signup-retry-required':'sign-in-required';}}}
    },
    start:async(mode='restore',remember=true)=>{
      if(location.origin+location.pathname!==REDIRECT||location.search)throw Error('Canonical app URL required');
      if(!['restore','login','signup','google'].includes(mode))throw Error('Known session flow required');
      if(mode!=='restore'){forgetView();forgetProfile();profileRevoked=false;}
      const carry=sharingEnabled&&route==='invite'?inviteToken:null;clear();if(carry){inviteToken=carry;stashInvite(carry);}const attempt=generation,verifier=random(),state=random(),challenge=encode(new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(verifier))));
      if(attempt!==generation)return;
      if(mode==='restore'){if(!await takeLease(state,()=>attempt===generation)){if(attempt===generation)status='session-paused';return;}if(attempt!==generation){releaseLease(state);return;}}
      try{
      sessionStorage.setItem(KEY,JSON.stringify({verifier,state,...(mode==='restore'?{restore:true}:{}),...(route&&route!=='invite'?{route}:{}),...(sharingEnabled&&route==='invite'?{inviteContinuation:true}:{}),created:Date.now(),...(mode==='google'?{action:'google'}:{}),...(carry?{inviteContinuation:true,inviteAuto:mode==='signup'}:{}),...(mode==='restore'?{view}:{})}));
      const url=new URL(API+(mode==='google'?'/auth/google/start':mode==='signup'?'/auth/signup/start':mode==='login'?'/auth/login/start':'/auth/restore'));const report=mode==='restore'?undefined:platformReport();url.search=new URLSearchParams({challenge,state,redirect_uri:REDIRECT,...(mode==='restore'?{restore_v:'1'}:{}),...(mode==='google'?{remember:remember?'yes':'no'}:{}),...(report?{platform:JSON.stringify(report)}:{})});location.assign(url.href);}catch(err){if(mode==='restore')releaseLease(state);throw err;}
    },
  }),writable:false,configurable:false});
})();
