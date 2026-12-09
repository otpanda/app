/* Inactive browser requester transport. Loaded only by its qualification host.
 * Request keys are non-extractable CryptoKeys in IndexedDB, not localStorage.
 * No access token is persisted. A caller must adopt a claim through the existing
 * session bootstrap; this object never treats a QR, status or claim as a login.
 */
(() => {
  'use strict';
  const API='https://otpanda-api.abrahammurciano.workers.dev';
  const ID=/^[A-Za-z0-9_-]{12}$/;
  const TOKEN=/^otpda_[A-Za-z0-9_-]{55}$/;
  const enc=b=>btoa(String.fromCharCode(...new Uint8Array(b))).replaceAll('+','-').replaceAll('/','_').replaceAll('=','');
  const random=()=>enc(crypto.getRandomValues(new Uint8Array(32)));
  // Self-declared platform report (display only, never authority). Anything odd means no report: it must never break a sign-in.
  const platformReport=()=>{try{const ua=globalThis.navigator?.userAgent??'';const browser=/Edg\//.test(ua)?'edge':/OPR\//.test(ua)?'opera':/SamsungBrowser\//.test(ua)?'samsung':/Chrome\//.test(ua)?'chrome':/Firefox\//.test(ua)?'firefox':/Safari\//.test(ua)?'safari':'other';const os=/Windows/.test(ua)?'windows':/Android/.test(ua)?'android':/iPhone|iPad|iPod/.test(ua)?'ios':/CrOS/.test(ua)?'chromeos':/Mac OS X|Macintosh/.test(ua)?'mac':/Linux/.test(ua)?'linux':'other';return {browser,os,name:null};}catch{return undefined;}};
  const message=(purpose,id,at)=>new TextEncoder().encode(JSON.stringify(['otpanda-phone-signin-v1',purpose,id,at]));
  function indexedStore(){
    let opened;
    const db=()=>opened??=new Promise((resolve,reject)=>{const r=indexedDB.open('otpanda-phone-requester-v1',1);r.onupgradeneeded=()=>r.result.createObjectStore('pending');r.onsuccess=()=>resolve(r.result);r.onerror=()=>reject(Error('Phone sign-in storage unavailable'));});
    const transaction=async(mode,operation)=>{const d=await db();return new Promise((resolve,reject)=>{const t=d.transaction('pending',mode,mode==='readwrite'?{durability:'strict'}:undefined),s=t.objectStore('pending');let value;const r=operation(s);r.onsuccess=()=>value=r.result;t.oncomplete=()=>resolve(value);t.onerror=t.onabort=()=>reject(Error('Phone sign-in storage unavailable'));});};
    return {read:()=>transaction('readonly',s=>s.get('active')),write:v=>transaction('readwrite',s=>s.put(v,'active')),clear:()=>transaction('readwrite',s=>s.delete('active')),sessionRead:()=>transaction('readonly',s=>s.get('session')),sessionWrite:v=>transaction('readwrite',s=>s.put(v,'session')),sessionClear:()=>transaction('readwrite',s=>s.delete('session'))};
  }
  function create({store=indexedStore(),fetchImpl=globalThis.fetch.bind(globalThis),now=Date.now,mono=()=>performance.now()}={}){
    let current,flight;
    // Server-time estimate, memory only (the stored record is unchanged). The phone wall clock is never compared with a server instant.
    // Signing uses the receipt anchor (never later than the server, which rejects a future `at`); expiry uses the send anchor (never earlier than the server).
    let srv=null,srvSent=0,srvRecv=0,srvWall=0,legacy=false,failedAt=null;
    const instant=v=>Number.isSafeInteger(v)&&v>=0;
    const anchor=(server,sent,recv)=>{srv=server;srvSent=sent;srvRecv=recv;srvWall=now();};
    // Usable only while monotonic and wall clocks agree (a sleep or clock change breaks that; never guess then).
    const usable=()=>{if(srv===null)return false;const m=mono()-srvRecv,w=now()-srvWall;return m>=0&&Math.abs(w-m)<=5000;};
    const fresh=()=>usable()&&mono()-srvRecv<60000;
    const sync=async()=>{if(legacy||fresh())return;if(failedAt!==null&&mono()-failedAt<15000)return;const sent=mono();
      try{const r=await fetchImpl(API+'/auth/phone-signin/time',{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{'Content-Type':'application/json'},body:'{}'});
        if(r.ok){const t=JSON.parse(await r.text());if(instant(t.serverNow)){anchor(t.serverNow,sent,mono());failedAt=null;return;}}
        else if(r.status===404){legacy=true;return;}}catch{}
      failedAt=mono();};
    const signAt=()=>{if(legacy)return now();if(!usable())throw Error('Phone clock unavailable');return Math.floor(srv+(mono()-srvRecv));};
    const expiryKnown=()=>legacy||usable();
    const expiryNow=()=>legacy?now():Math.ceil(srv+(mono()-srvSent));
    // null = unknown: never clears the record; the signed server call decides.
    const expired=async at=>{await sync();return expiryKnown()?at<=expiryNow():null;};
    const post=async(path,body)=>{let r;try{r=await fetchImpl(API+'/auth/phone-signin/'+path,{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)});}catch{throw Error('Phone sign-in service unavailable');}if(!r.ok)throw Error('Phone sign-in request refused');const text=await r.text();if(new TextEncoder().encode(text).length>8192)throw Error('Invalid phone sign-in response');return JSON.parse(text);};
    const exclusive=fn=>{const execute=()=>globalThis.navigator?.locks ? navigator.locks.request('otpanda-phone-requester-v1',fn) : Promise.reject(Error('Phone sign-in needs browser lock support'));const result=(flight??Promise.resolve()).catch(()=>{}).then(execute);flight=result;return result.finally(()=>{if(flight===result)flight=undefined;});};
    const read=async()=>{const p=await store.read();if(!p)return null;if(Number.isSafeInteger(p.expiresAt)&&(await expired(p.expiresAt))===true){await store.clear();current=undefined;return null;}if(p.version!==1||!ID.test(p.requestId)||!TOKEN.test(p.rendezvous)||!Number.isSafeInteger(p.expiresAt)||typeof p.verifier!=='string'||!/^[-_A-Za-z0-9]{43}$/.test(p.verifier)||p.key?.type!=='private'||p.key.extractable!==false){await store.clear();current=undefined;return null;}return current=p;};
    const signed=async(p,purpose)=>{await sync();const at=signAt();return {request_id:p.requestId,at,signature:enc(await crypto.subtle.sign({name:'ECDSA',hash:'SHA-256'},p.key,message(purpose,p.requestId,at)))};};
    const shown=p=>({requestId:p.requestId,expiresAt:p.expiresAt,qr:JSON.stringify(['otpanda-phone-signin',1,p.requestId,p.rendezvous])});
    return Object.freeze({
      withSession:fn=>navigator.locks.request('otpanda-phone-session-v1',()=>fn({read:store.sessionRead,write:store.sessionWrite,clear:store.sessionClear})),
      start:()=>exclusive(async()=>{const existing=await read();if(existing){let legacyRecord=false;try{const s=await post('status',await signed(existing,'status'));legacyRecord=s.instant===false;}catch{}if(!legacyRecord)return shown(existing);await store.clear();}const pair=await crypto.subtle.generateKey({name:'ECDSA',namedCurve:'P-256'},false,['sign','verify']);const exported=await crypto.subtle.exportKey('jwk',pair.publicKey),jwk={kty:exported.kty,crv:exported.crv,x:exported.x,y:exported.y};const verifier=random(),challenge=enc(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(verifier)));const sent=mono();let b;try{b=await post('begin',{request_key_jwk:jwk,challenge,instant:true});}catch(e){await sync();if(legacy)throw Error('phone_server_update_required');throw e;}const recv=mono();if(!ID.test(b.requestId)||!TOKEN.test(b.rendezvous)||!instant(b.expiresAt))throw Error('Invalid phone sign-in response');if('serverNow' in b){const life=b.expiresAt-b.serverNow;if(!instant(b.serverNow)||life<=0||life>600000)throw Error('Invalid phone sign-in response');anchor(b.serverNow,sent,recv);}else if(b.expiresAt<=now()||b.expiresAt>now()+600000)throw Error('Invalid phone sign-in response');const p={version:1,key:pair.privateKey,verifier,requestId:b.requestId,rendezvous:b.rendezvous,created:now(),expiresAt:b.expiresAt,claimNonce:random()};await store.write(p);current=p;return shown(p);}),
      resume:()=>exclusive(async()=>{const p=await read();if(!p)return null;const s=await post('status',await signed(p,'status'));if(!['pending','approved','denied','expired'].includes(s.status)||s.expiresAt!==p.expiresAt)throw Error('Invalid phone sign-in response');if(s.status!=='pending')return {status:s.status,expiresAt:s.expiresAt};return shown(p);}),
      status:()=>exclusive(async()=>{const p=await read();if(!p)return {status:'expired'};const s=await post('status',await signed(p,'status'));if(!['pending','approved','denied','expired'].includes(s.status)||s.expiresAt!==p.expiresAt)throw Error('Invalid phone sign-in response');return {status:s.status,expiresAt:s.expiresAt};}),
      // One socket per mounted requester screen. No polling. A fresh signed
      // ticket is minted per reconnect; the socket carries content-free hints.
      watch:onChanged=>{
        let stopped=false,socket,timer,failures=0,terminal;
        const check=()=>exclusive(async()=>{
          if(stopped||terminal)return terminal;
          const p=await read();if(!p){terminal='expired';onChanged({status:terminal});return terminal;}
          const st=await post('status',await signed(p,'status'));
          if(!['pending','approved','denied','expired'].includes(st.status)||st.expiresAt!==p.expiresAt)throw Error();
          if(st.status!=='pending'){terminal=st.status;clearTimeout(timer);socket?.close();}
          if(!stopped)onChanged({...shown(p),status:st.status});return st.status;
        });
        const reconnect=()=>{if(stopped||terminal)return;clearTimeout(timer);timer=setTimeout(connect,Math.min(30000,1000*2**Math.min(failures++,5)));};
        const connect=async()=>{
          if(stopped||terminal)return;
          try{
            if(await check()!=='pending'||stopped)return;
            const t=await exclusive(async()=>{const p=await read();if(!p)throw Error();return post('wait-ticket',await signed(p,'ticket'));});
            if(!/^ps1\.[A-Za-z0-9_-]{16}\.[A-Za-z0-9_-]{43}$/.test(t.ticket)||(expiryKnown()&&t.expiresAt<=expiryNow()))throw Error();
            if(stopped||terminal)return;
            socket=new WebSocket(API.replace('https:','wss:')+'/auth/phone-signin/wait',['otpanda.v1',t.ticket]);
            socket.onopen=()=>{failures=0;void check().catch(()=>{if(!terminal&&!stopped)onChanged({status:'unavailable'});});};
            socket.onmessage=e=>{if(e.data==='{"v":1,"t":"changed"}')void check().catch(()=>{if(!terminal&&!stopped)onChanged({status:'unavailable'});});};
            socket.onclose=()=>{void check().then(state=>{if(state==='pending')reconnect();}).catch(()=>{if(!terminal&&!stopped)onChanged({status:'unavailable'});reconnect();});};
            socket.onerror=()=>{};
          }catch{
            try{if(await check()!=='pending')return;}catch{if(!terminal&&!stopped)onChanged({status:'unavailable'});}
            reconnect();
          }
        };
        void connect();return ()=>{stopped=true;clearTimeout(timer);socket?.close();};
      },
      claim:()=>exclusive(async()=>{const p=await read();if(!p)throw Error('Phone sign-in expired');if(p.exchange&&TOKEN.test(p.exchange)&&Number.isSafeInteger(p.exchangeExpiresAt)&&(await expired(p.expiresAt))!==true)return {exchange:p.exchange,verifier:p.verifier,exchangeExpiresAt:p.exchangeExpiresAt};const report=platformReport();const c=await post('claim',{...await signed(p,'claim'),verifier:p.verifier,claim_nonce:p.claimNonce,kind:'web',...(report?{platform:report}:{})});if(!['claimed','existing'].includes(c.outcome)||c.kind!=='web'||!TOKEN.test(c.exchange)||!Number.isSafeInteger(c.exchangeExpiresAt)||(expiryKnown()&&c.exchangeExpiresAt<=expiryNow()))throw Error('Phone sign-in could not be completed');p.exchange=c.exchange;p.exchangeExpiresAt=c.exchangeExpiresAt;await store.write(p);return {exchange:c.exchange,verifier:p.verifier,exchangeExpiresAt:c.exchangeExpiresAt};}),
      // The exchange replay is bound to this exact renewal key. Persist it
      // before any exchange POST so a lost response or reload can retry safely.
      exchangeProfile:()=>exclusive(async()=>{const p=await read();if(!p)throw Error('Phone sign-in expired');if(!p.renewalKey){const pair=await crypto.subtle.generateKey({name:'ECDSA',namedCurve:'P-256'},false,['sign','verify']);p.renewalKey=pair.privateKey;p.renewalPublic=enc(await crypto.subtle.exportKey('raw',pair.publicKey));await store.write(p);}if(p.renewalKey.type!=='private'||p.renewalKey.extractable!==false||typeof p.renewalPublic!=='string'||!/^B[A-Za-z0-9_-]{86}$/.test(p.renewalPublic))throw Error('Invalid phone renewal key');return {key:p.renewalKey,publicKey:p.renewalPublic};}),
      // Called ONLY once the existing session consumer confirms adoption.
      complete:()=>exclusive(async()=>{await store.clear();current=undefined;}),
    });
  }
  Object.defineProperty(globalThis,'OTPandaPhoneRequester',{value:Object.freeze({create}),writable:false,configurable:false});
})();
