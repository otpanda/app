import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
import { createExtensionAuth } from './extension-auth.mjs';
const source=await readFile(new URL('./extension-session.js',import.meta.url),'utf8');
test('real worker Retry-After reaches popup Dart wire field for both read endpoints',async()=>{
  for(const path of ['/v1/manage/active-codes','/v1/manage/entries'])for(const seconds of [120,600,7200,undefined,-1,1.5]){
    const data=new Map([['access',{token:'synthetic',receivedAt:Date.now()}]]);
    const auth=createExtensionAuth({api:'https://api.example',webUrl:'https://web.example',redirectKey:'chrome',records:{load:async()=>({deviceId:'synthetic',privateKey:{},publicKey:'synthetic'})},session:{get:async k=>data.get(k),set:async(k,v)=>data.set(k,v),remove:async k=>data.delete(k)},fetch:async()=>({status:429,headers:new Map(seconds===undefined?[]:[['retry-after',String(seconds)]]),text:async()=>'{}'})});
    const context={chrome:{runtime:{id:'synthetic',getURL:p=>'chrome-extension://synthetic/'+p,onMessage:{addListener(){}},sendMessage:async m=>({ok:true,value:m.type==='status'?await auth.status():await auth.read(m.path),identityVersion:auth.identityVersion()})}},setTimeout,clearTimeout,Date,Math};
    vm.createContext(context);vm.runInContext(source,context);await context.OTPandaSession.ready;
    const result=await context.OTPandaSession.read(path);
    assert.equal(result.status,429);assert.equal(result.body,'{}');
    assert.equal(result.retryAfterSeconds,Number.isSafeInteger(seconds)&&seconds>0?Math.min(seconds,3600):undefined);
  }
});
