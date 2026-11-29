const {test}=require('node:test');const assert=require('node:assert/strict');const vm=require('node:vm');const fs=require('node:fs');const real=require('node:crypto').webcrypto;
test('Firefox public JWK metadata is canonicalized without weakening private key custody',async()=>{
 let record,request,privateExports=0;
 const subtle=new Proxy(real.subtle,{get(target,key){if(key==='exportKey')return async(format,k)=>{if(k.type==='private')privateExports++;const jwk=await target.exportKey(format,k);return {...jwk,alg:'ES256',kid:'browser-metadata'};};const v=target[key];return typeof v==='function'?v.bind(target):v;}});
 const now=Date.now();const c={crypto:{subtle,getRandomValues:v=>real.getRandomValues(v)},TextEncoder,Uint8Array,Date,performance,btoa:s=>Buffer.from(s,'binary').toString('base64'),navigator:{locks:{request:(_n,f)=>f()}},fetch:async()=>{throw Error('unexpected network')}};
 vm.createContext(c);vm.runInContext(fs.readFileSync('tool/phone-signin-requester.js','utf8'),c);
 const api=c.OTPandaPhoneRequester.create({store:{read:async()=>record,write:async v=>record=v,clear:async()=>record=undefined},fetchImpl:async(url,o)=>{request=JSON.parse(o.body);assert.ok(url.endsWith('/begin'));return {ok:true,text:async()=>JSON.stringify({requestId:'A'.repeat(12),rendezvous:'otpda_'+'B'.repeat(55),expiresAt:now+600000,serverNow:now})};},now:()=>now,mono:()=>0});
 const shown=await api.start();assert.equal(shown.requestId,'A'.repeat(12));assert.deepEqual(Object.keys(request.request_key_jwk).sort(),['crv','kty','x','y']);assert.equal(request.request_key_jwk.kty,'EC');assert.equal(request.request_key_jwk.crv,'P-256');assert.equal(record.key.type,'private');assert.equal(record.key.extractable,false);assert.equal(privateExports,0);
});
