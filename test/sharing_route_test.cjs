const {test}=require('node:test');const assert=require('node:assert/strict');const vm=require('node:vm');const fs=require('node:fs');
const boot=fs.readFileSync('tool/session-bootstrap.js','utf8');
function load(hash){
  const location={origin:'https://otpanda.github.io',pathname:'/app/',search:'',hash,assign(){}};
  const ctx={AbortController,setTimeout,clearTimeout,URL,URLSearchParams,TextEncoder,TextDecoder,Uint8Array,crypto:require('node:crypto').webcrypto,atob:s=>Buffer.from(s,'base64').toString('binary'),btoa:s=>Buffer.from(s,'binary').toString('base64'),
    localStorage:{getItem:()=>null,setItem(){},removeItem(){}},sessionStorage:{getItem:()=>null,setItem(){},removeItem(){}},
    history:{replaceState(a,b,u){const q=u.indexOf('#');location.hash=q<0?'':u.slice(q);},pushState(a,b,u){const q=u.indexOf('#');location.hash=q<0?'':u.slice(q);}},location,
    fetch:async()=>{throw Error('no network')},addEventListener(){},document:{}};
  ctx.globalThis=ctx;vm.createContext(ctx);vm.runInContext(boot,ctx);return {ctx,location};
}
// The selection toolbar's Share navigates to the 'sharing' detail route
// (lib/detail_routes.dart); the JS router must accept it or the tap dies.
test('the sharing detail route is navigable and lands in the hash',()=>{
  const e=load('#/codes');
  e.ctx.OTPandaNavigation.go('sharing');
  assert.equal(e.location.hash,'#/sharing');
  assert.equal(e.ctx.OTPandaNavigation.current(),'sharing');
});
test('loading #/sharing keeps the route instead of falling back to codes',()=>{
  const e=load('#/sharing');
  assert.equal(e.ctx.OTPandaNavigation.current(),'sharing');
});
test('unknown routes still throw rather than navigate',()=>{
  const e=load('#/codes');
  assert.throws(()=>e.ctx.OTPandaNavigation.go('nope'));
});
