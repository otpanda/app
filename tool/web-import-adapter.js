// Unmounted web import adapter. No storage-persistence request or session authority.
// The caller owns authenticated transport, proof, identity and lifecycle checks.
export function importRecord(raw) {
  if (typeof raw !== 'string' || new TextEncoder().encode(raw).length > 1024) throw Error('Import recovery unavailable');
  let v; try { v=JSON.parse(raw); } catch { throw Error('Import recovery unavailable'); }
  const id=x=>typeof x==='string'&&/^[A-Za-z0-9_-]{1,128}$/.test(x);
  // v2 records predate the protocol field; they are protocol 2 attempts.
  const keys=v&&!Array.isArray(v)&&typeof v==='object'?Object.keys(v).sort().join(','):'';
  const legacy=keys==='admissionId,count,deviceId,nonce,outcome,ownerId,v'&&v.v===2;
  const shaped=keys==='admissionId,count,deviceId,nonce,outcome,ownerId,protocol,v'&&v.v===3&&v.protocol===3;
  if (!v || Array.isArray(v) || typeof v!=='object' || (!legacy&&!shaped) || !id(v.ownerId) || !id(v.deviceId) || typeof v.nonce!=='string' || !/^v2:[A-Za-z0-9_-]{22,61}$/.test(v.nonce) || typeof v.admissionId!=='string' || !/^[A-Za-z0-9_-]{22,64}$/.test(v.admissionId) || !Number.isInteger(v.count) || v.count<1 || v.count>200 || !['pending','saved','fenced'].includes(v.outcome)) throw Error('Import recovery unavailable');
  return {...v,protocol:legacy?2:v.protocol};
}

// Matches ImportAttempt.encode field order regardless of input whitespace/order.
// Decoded v2 records re-encode as v3 with protocol 2, exactly like Dart.
export function encodeImportRecord(raw) {
  const {ownerId,deviceId,nonce,admissionId,count,outcome,protocol}=importRecord(raw);
  return JSON.stringify({v:3,ownerId,deviceId,nonce,admissionId,count,outcome,protocol});
}

export function browserImportJournal({indexedDB=globalThis.indexedDB,name='otpanda-import-recovery-v2'}={}) {
  let opening;
  const open=()=>opening??=(async()=>{
    if (!indexedDB) throw Error('Import recovery unavailable');
    return new Promise((resolve,reject)=>{
      const r=indexedDB.open(name,1);
      r.onupgradeneeded=()=>r.result.createObjectStore('admission');
      r.onerror=()=>reject(Error('Import recovery unavailable'));
      r.onblocked=()=>reject(Error('Import recovery unavailable'));
      r.onsuccess=()=>{const db=r.result;db.onversionchange=()=>db.close();resolve(db);};
    });
  })();
  const transaction=async(mode,action)=>{
    const db=await open();
    return new Promise((resolve,reject)=>{
      let result,tx;
      try {
        // Strict durability is requested, not guaranteed where unsupported.
        if(mode==='readwrite') {
          try {tx=db.transaction('admission',mode,{durability:'strict'});}
          catch(e) {if(!(e instanceof TypeError))throw e;tx=db.transaction('admission',mode);}
        } else tx=db.transaction('admission',mode);
        const store=tx.objectStore('admission'),q=store.get('one');
        q.onsuccess=()=>{try{const old=q.result===undefined?undefined:encodeImportRecord(q.result);result=action(store,old);}catch{tx.abort();}};
        tx.oncomplete=()=>resolve(result);
        tx.onerror=tx.onabort=()=>reject(Error('Import recovery unavailable'));
      } catch {reject(Error('Import recovery unavailable'));}
    });
  };
  return Object.freeze({
    read:()=>transaction('readonly',(_s,old)=>old??null),
    notice:async(owner,expected)=>{if(typeof owner!=='string'||!/^[A-Za-z0-9_-]{1,128}$/.test(owner))throw Error('Invalid notice owner');const db=await open();return new Promise((resolve,reject)=>{let value=null;const tx=db.transaction('admission',expected?'readwrite':'readonly'),store=tx.objectStore('admission'),q=store.get('notice');q.onsuccess=()=>{try{const raw=q.result;if(raw===undefined)return;const v=JSON.parse(raw);if(v.v!==1||Object.keys(v).sort().join(',')!=='count,outcome,ownerId,resultId,v'||typeof v.ownerId!=='string'||!['saved','fenced'].includes(v.outcome)||!Number.isInteger(v.count)||v.count<1||v.count>200||typeof v.resultId!=='string')throw Error();if(v.ownerId!==owner)return;if(expected){if(expected===raw)store.delete('notice');}else value=raw;}catch{if(expected&&q.result===expected)store.delete('notice');}};tx.oncomplete=()=>resolve(value);tx.onerror=tx.onabort=()=>reject(Error('Import result unavailable'));});},
    claim:async raw=>{raw=encodeImportRecord(raw);const v=importRecord(raw);if(v.outcome!=='pending')throw Error('Pending import required');return transaction('readwrite',(s,old)=>{if(old!==undefined)return false;s.add(raw,'one');return true;});},
    replace:async(expected,raw)=>{expected=encodeImportRecord(expected);raw=encodeImportRecord(raw);const a=importRecord(expected),b=importRecord(raw);if(a.outcome!=='pending'||!['saved','fenced'].includes(b.outcome)||['ownerId','deviceId','nonce','admissionId','count'].some(k=>a[k]!==b[k]))throw Error('Terminal import required');return transaction('readwrite',(s,old)=>{if(old!==expected)return false;s.put(raw,'one');return true;});},
    // A pending record is dropped with no result notice: the server answered
    // without saving and the review page already said so.
    clear:async expected=>{expected=encodeImportRecord(expected);const a=importRecord(expected);return transaction('readwrite',(s,old)=>{if(old!==expected)return false;if(a.outcome!=='pending')s.put(JSON.stringify({v:1,ownerId:a.ownerId,outcome:a.outcome,count:a.count,resultId:a.admissionId}),'notice');s.delete('one');return true;});},
  });
}

const paths=new Map([
  // Protocol 3: the begin request itself commits the whole batch, so it
  // carries the client-chosen admission id. No finish ceremony exists.
  ['/v1/manage/totp/batch-begin','admissionId,batchNonce,items,protocol'],
  // Outcome/recover also serve protocol 2 attempts journaled by older clients.
  ['/v1/manage/totp/batch-recover','admissionId,batchNonce,protocol,recover'],
  ['/v1/manage/totp/batch-outcome','admissionId,batchNonce,fence,protocol'],
]);
export function importBodyAllowed(path,body) {
  if(!body||Array.isArray(body)||typeof body!=='object'||(body.protocol!==2&&body.protocol!==3)||Object.keys(body).sort().join(',')!==paths.get(path)||(path.endsWith('batch-begin')&&body.protocol!==3)||(path.endsWith('batch-recover')&&body.recover!==true)||(path.endsWith('batch-outcome')&&body.fence!==true))return false;
  try{return new TextEncoder().encode(JSON.stringify(body)).length<=(path.endsWith('batch-begin')?262144:65536);}catch{return false;}
}

// Caller contract: once the committing batch-begin dispatch begins, ANY failure
// remains pending and reconcile-only. Network loss, stale session, invalid/oversize
// response never imply not-saved and never authorize a begin retry or a fresh claim.
// Session capabilities are injected by the host closure, never published as data.
export function browserImportTransport({maintain,current,access,generation,fetchImpl=fetch,assertion,api='https://otpanda-api.abrahammurciano.workers.dev'}) {
  const check=epoch=>{if(!current()||generation()!==epoch)throw Error('Import session changed');};
  return Object.freeze({
    post:async(path,body)=>{
      if(!importBodyAllowed(path,body))throw Error('Import request refused');
      const epoch=generation();check(epoch);
      if(!await maintain())throw Error('Import session unavailable');check(epoch);
      const token=access();if(!token)throw Error('Import session unavailable');
      const r=await fetchImpl(api+path,{method:'POST',credentials:'omit',cache:'no-store',redirect:'error',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:JSON.stringify(body)});check(epoch);
      const reader=r.body?.getReader();if(!reader)throw Error('Import response unavailable');
      let text='',size=0;const decoder=new TextDecoder('utf-8',{fatal:true});
      try{for(;;){const{done,value}=await reader.read();check(epoch);if(done)break;size+=value.byteLength;if(size>65536)throw Error('Import response unavailable');text+=decoder.decode(value,{stream:true});}text+=decoder.decode();}catch(e){try{await reader.cancel();}catch{}throw e;}finally{reader.releaseLock();}
      check(epoch);let value;try{value=JSON.parse(text);}catch{throw Error('Import response unavailable');}
      return {status:r.status,body:value};
    },
    prove:async begin=>{const epoch=generation();check(epoch);const value=await assertion(begin);check(epoch);return value;},
  });
}
