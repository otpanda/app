const test=require('node:test'),assert=require('node:assert/strict');
const {parseDesktopIntent,validLoopback,validReturn}=require('../tool/desktop-launch-intent.js');
const C='A'.repeat(43),S='B'.repeat(43),R='http://127.0.0.1:49217/cb/'+'c'.repeat(32);
const launch=r=>'#'+new URLSearchParams({desktop:'1',challenge:C,state:S,redirect_uri:r});
test('desktop launch uses exact loopback URL and PKCE state',()=>{assert.deepEqual(parseDesktopIntent(launch(R)),{challenge:C,state:S,redirect_uri:R});});
test('desktop rejects unsafe redirect spellings and paths',()=>{for(const r of ['http://localhost:49217/cb/'+'c'.repeat(32),R.replace('127.0.0.1','127.1'),R.replace(':49217',':08080'),R.replace(':49217',':80'),R.replace(':49217',':1023'),R+'?x=1',R+'#x',R+'/',R.replace('/cb/','/other/'),R.replace('http:','https:'),R.replace('127.0.0.1','user@127.0.0.1')]){assert.equal(validLoopback(r),null,r);assert.equal(parseDesktopIntent(launch(r)),null,r);}});
test('desktop launch rejects duplicate or unrelated keys and malformed token',()=>{for(const h of [launch(R)+'&state='+S,launch(R)+'&extension=1',launch(R).replace(C,'bad'),launch(R).replace('desktop=1','desktop=0')])assert.equal(parseDesktopIntent(h),null,h);});
test('desktop callback must match exact receiver and query state with one code',()=>{const ok=R+'?code='+C+'&state='+S;assert.equal(validReturn(ok,S,R),ok);for(const v of [ok.replace(':49217',':49218'),ok.replace('/cb/','/wrong/'),ok.replace(S,'X'.repeat(43)),ok+'&code='+C,ok+'#x',R+'#code='+C+'&state='+S,ok.replace(C,'short')])assert.equal(validReturn(v,S,R),null,v);});
