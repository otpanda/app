/* Strict Pages-side desktop sign-in handoff. No storage or navigation. */
(() => {
  'use strict';
  const OPAQUE = /^[A-Za-z0-9_-]{43}$/;
  function validLoopback(value) {
    if (typeof value !== 'string' || value.length > 256) return null;
    let u;
    try { u = new URL(value); } catch { return null; }
    if (u.href !== value || u.protocol !== 'http:' || u.hostname !== '127.0.0.1' || u.username || u.password || u.hash || u.search || !/^[1-9][0-9]{3,4}$/.test(u.port) || Number(u.port) < 1024 || Number(u.port) > 65535 || !/^\/cb\/[A-Za-z0-9_-]{16,64}$/.test(u.pathname)) return null;
    return value;
  }
  function parseDesktopIntent(hash) {
    if (typeof hash !== 'string' || !hash.startsWith('#') || hash.length > 1024) return null;
    const p = new URLSearchParams(hash.slice(1));
    if ([...p.keys()].sort().join(',') !== 'challenge,desktop,redirect_uri,state' || p.get('desktop') !== '1' || !OPAQUE.test(p.get('challenge')) || !OPAQUE.test(p.get('state'))) return null;
    const redirect_uri = validLoopback(p.get('redirect_uri'));
    return redirect_uri ? {challenge: p.get('challenge'), state: p.get('state'), redirect_uri} : null;
  }
  function validReturn(value, state, redirect_uri) {
    if (!validLoopback(redirect_uri) || typeof value !== 'string' || value.length > 1024) return null;
    let u;
    try { u = new URL(value); } catch { return null; }
    const base = new URL(redirect_uri);
    if (u.href !== value || u.origin !== base.origin || u.pathname !== base.pathname || u.username || u.password || u.hash) return null;
    if ([...u.searchParams.keys()].sort().join(',') !== 'code,state' || !OPAQUE.test(u.searchParams.get('code')) || u.searchParams.get('state') !== state || !OPAQUE.test(state)) return null;
    return u.href;
  }
  const api = Object.freeze({parseDesktopIntent, validLoopback, validReturn});
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else Object.defineProperty(globalThis, 'OTPandaDesktopIntent', {value: api});
})();
