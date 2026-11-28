import test from 'node:test';
import assert from 'node:assert/strict';
import {importRecord,encodeImportRecord,importBodyAllowed,browserImportTransport,browserImportJournal} from './web-import-adapter.js';
const record=()=>JSON.stringify({v:2,ownerId:'owner',deviceId:'a'.repeat(64),nonce:'v2:'+'n'.repeat(32),admissionId:'i'.repeat(32),count:2,outcome:'pending'});
test('journal codec refuses extra secret fields, corruption and invalid identities',()=>{
  assert.equal(importRecord(record()).count,2);
  for(const raw of ['no',JSON.stringify({...JSON.parse(record()),secret:'forbidden'}),JSON.stringify({...JSON.parse(record()),count:0}),JSON.stringify({...JSON.parse(record()),deviceId:''})])assert.throws(()=>importRecord(raw));
});
test('unavailable journal fails closed without memory fallback',async()=>{
  await assert.rejects(browserImportJournal({indexedDB:null}).read());
});
test('transport exact allowlist and session change reject old response/proof',async()=>{
  let epoch=1,release,calls=0;const held=new Promise(r=>release=r);
  const transport=browserImportTransport({maintain:async()=>true,current:()=>true,access:()=> 'synthetic',generation:()=>epoch,fetchImpl:async()=>{calls++;return held;},assertion:async()=>{await held;return {};}});
  const body={protocol:2,batchNonce:'v2:'+'n'.repeat(32),items:[]};
  assert.equal(importBodyAllowed('/v1/manage/totp/export-begin',body),false);
  await assert.rejects(transport.post('/v1/manage/totp/export-begin',body));assert.equal(calls,0);
  const post=transport.post('/v1/manage/totp/batch-begin',body);const proof=transport.prove({});await new Promise(r=>setImmediate(r));epoch++;
  release(new Response('{}'));await assert.rejects(post,/session changed/);await assert.rejects(proof,/session changed/);
});
test('lost finish reply is reported unavailable, never retried by transport',async()=>{
  let calls=0;const t=browserImportTransport({maintain:async()=>true,current:()=>true,access:()=> 'synthetic',generation:()=>1,fetchImpl:async()=>{calls++;throw Error('lost response');},assertion:async()=>({})});
  await assert.rejects(t.post('/v1/manage/totp/batch-finish',{protocol:2,admissionId:'i',batchNonce:'n',items:[],token:'synthetic',response:{}}));assert.equal(calls,1);
});

test('canonical record encoding matches Dart order and bad mutations reject asynchronously',async()=>{
 const raw=record(), v=JSON.parse(raw);
 assert.equal(encodeImportRecord(JSON.stringify(Object.fromEntries(Object.entries(v).reverse()),null,2)),raw);
 const j=browserImportJournal({indexedDB:null});
 for(const op of [()=>j.claim('bad'),()=>j.replace(raw,'bad'),()=>j.clear('bad'),()=>j.clear(raw)]) {
   let promise;assert.doesNotThrow(()=>promise=op());await assert.rejects(promise);
 }
});
test('finish invalid and oversize replies fail once with no internal retry',async()=>{
 for(const response of ['invalid','x'.repeat(65537)]) {
  let calls=0;const t=browserImportTransport({maintain:async()=>true,current:()=>true,access:()=> 'synthetic',generation:()=>1,fetchImpl:async()=>{calls++;return new Response(response);},assertion:async()=>({})});
  await assert.rejects(t.post('/v1/manage/totp/batch-finish',{protocol:2,admissionId:'i',batchNonce:'n',items:[],token:'synthetic',response:{}}));assert.equal(calls,1);
 }
});
