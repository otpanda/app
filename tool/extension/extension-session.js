'use strict';
// Popup side of the sign-in bridge. It holds no key, record, verifier or bearer: every call is a message to the
// background worker. Reads are limited to the three GET routes the API gives an extension session; everything else
// is answered here as unsupported (503) with no message, no renew and no change of state.
(() => {
  const READ_PATHS = ['/v1/manage/entries', '/v1/manage/active-codes', '/v1/manage/entry/domains'];
  const unsupported = async () => ({ status: 503, body: JSON.stringify({ error: 'unsupported' }) });
  let boundVersion, invalidation = 0, userAction = 0;
  let status = 'idle', expires = 0;
  const identityListeners = new Set();
  const loseIdentity = () => {
    invalidation++; status = 'idle'; expires = 0;
    for (const listener of [...identityListeners]) { try { listener('identity-lost'); } catch {} }
  };
  // Register before the first status request. Only our worker may invalidate a view.
  const identityEvent = (message, sender) => {
    if (sender.id !== chrome.runtime.id || sender.url !== chrome.runtime.getURL('background.js') ||
        message?.type !== 'otpanda-identity-invalidated' || typeof message.previous !== 'string' ||
        typeof message.current !== 'string') return;
    if (boundVersion === message.previous || boundVersion === undefined) loseIdentity();
  };
  chrome.runtime.onMessage?.addListener(identityEvent);
  globalThis.addEventListener?.('unload', () => chrome.runtime.onMessage?.removeListener(identityEvent), { once: true });
  const send = async m => {
    const before = invalidation, boundAtStart = boundVersion;
    const r = await chrome.runtime.sendMessage(m);
    // A late old call must not sign out a surface that has since rebound.
    if (m.type !== 'signIn' && boundAtStart !== undefined && boundVersion !== boundAtStart) throw Error('identity-changed');
    if (r?.identityChanged || (m.type !== 'signIn' && before !== invalidation) ||
        (m.type !== 'signIn' && boundVersion !== undefined && r?.identityVersion !== undefined && r.identityVersion !== boundVersion)) {
      loseIdentity(); throw Error('identity-changed');
    }
    if (!r || r.ok !== true) throw Error('unavailable');
    if (typeof r.identityVersion === 'string') boundVersion = r.identityVersion;
    return r.value;
  };
  // A frozen/hidden surface may miss a runtime event. Reconcile before reuse.
  globalThis.addEventListener?.('focus', () => { send({ type: 'status' }).catch(() => {}); });
  globalThis.document?.addEventListener?.('visibilitychange', () => {
    if (document.visibilityState === 'visible') send({ type: 'status' }).catch(() => {});
  });
  const map = s => (s === 'signed-in' ? 'restored' : s === 'signing-in' ? 'restoring' : 'idle');
  const ready = (async () => { try { status = map(await send({ type: 'status' })); } catch { status = 'idle'; } })();
  // The Flutter shell navigates through OTPandaNavigation (the web bootstrap provides it). In the popup the
  // route is plain in-memory state: no URL, no history, no storage.
  let route = 'codes';
  const listeners = new Set();
  Object.defineProperty(globalThis, 'OTPandaNavigation', {
    writable: false, configurable: false,
    value: Object.freeze({
      current: () => route,
      go: r => { if (typeof r !== 'string' || !/^[a-z0-9/_-]{1,64}$/.test(r)) return; route = r; for (const f of [...listeners]) { try { f(); } catch { /* listener errors stay local */ } } },
      listen: f => { if (typeof f === 'function') listeners.add(f); },
      unlisten: f => { listeners.delete(f); },
    }),
  });
  Object.defineProperty(globalThis, 'OTPandaSession', {
    writable: false, configurable: false,
    value: Object.freeze({
      ready,
      status: () => status,
      // Any sign-in entry opens the one identity window. The popup never sees what it returns.
      start: async () => {
        ++userAction;
        status = 'restoring';
        let r;
        try { r = await send({ type: 'signIn' }); } catch { status = 'idle'; throw Error('unavailable'); }
        status = r?.ok === true ? 'restored' : 'idle';
        if (!r?.ok) throw Error(r?.error ?? 'unavailable');
      },
      passkey: async () => { throw Error('unsupported'); },
      clear: () => {},
      logout: () => {
        const action = ++userAction;
        status = 'idle';
        chrome.runtime.sendMessage({ type: 'logout' }).then(r => {
          if (action !== userAction || status !== 'idle') return;
          for (const listener of [...identityListeners]) {
            try { listener(r?.ok === true ? 'logout-complete' : 'logout-failed'); } catch {}
          }
        }, () => {
          if (action !== userAction || status !== 'idle') return;
          for (const listener of [...identityListeners]) { try { listener('logout-failed'); } catch {} }
        });
      },
      read: async path => {
        if (!READ_PATHS.includes(path)) return { status: 503, body: JSON.stringify({ error: 'unsupported' }) };
        if (status !== 'restored') return { status: 401, body: '{}' };
        let r;
        try { r = await send({ type: 'read', path }); } catch (e) {
          if (status === 'idle') return { status: 401, body: '{}' };
          throw e;
        }
        // Signed out only when the worker says its record is actually gone. A final 401 or a failure stays unavailable.
        if (r.signedOut === true) status = 'idle';
        return { status: r.status, body: r.body, ...(r.status === 429 && Number.isSafeInteger(r.retryAfter) && r.retryAfter > 0 ? { retryAfterSeconds: Math.min(r.retryAfter, 3600) } : {}) };
      },
      organize: unsupported,
      copied: unsupported,
      // The worker renews the bearer; the popup only mirrors how long it is good for (from the worker's own receipt clock).
      maintain: async () => {
        try {
          const r = await send({ type: 'maintain' });
          if (r.ok) expires = Date.now() + r.validMs; else if (r.signedOut === true) status = 'idle';
        } catch { /* unavailable: keep the last view */ }
      },
      accessExpiresAt: () => expires,
      // Features the popup does not offer. Each one is an explicit, harmless no-op or an honest refusal.
      // Popup-lifetime socket only: it exists while the popup is open and closes with it. The worker returns a one-use
      // ticket (never the bearer). Any failure backs off 5s to 5min with jitter. A closed socket never clears the
      // record: 4401 forces one signed renew through the worker, and only a definitive renew 401 signs out.
      realtimeSubscribe: listener => {
        identityListeners.add(listener);
        let stopped = false, ws, timer, attempt = 0, t4408 = [], lost = false, stable, resetAttempt;
        const tell = r => { try { listener(r); } catch { /* listener errors never stop the socket */ } };
        const down = () => { if (!lost) { lost = true; tell('connection-lost'); } };
        const later = ms => { if (!stopped) timer = setTimeout(connect, ms); };
        const backoff = () => { down(); const base = Math.min(300000, 5000 * 2 ** Math.min(attempt++, 6)); later(base / 2 + Math.random() * base / 2); };
        const connect = async () => {
          if (stopped || status !== 'restored') return;
          let r;
          try { r = await send({ type: 'ticket' }); } catch { r = { unavailable: true }; }
          if (stopped) return;
          if (r.signedOut) { status = 'idle'; down(); return; }
          if (!r.ticket) return backoff();
          let w;
          try { w = new WebSocket(r.url, ['otpanda.v1', r.ticket]); } catch { return backoff(); }
          ws = w;
          // R1: an open socket proves nothing until it has stayed up. The refetch waits for the SAME connection to be stable
          // for 2s, and the backoff only resets after 30s, so accept-then-close cannot loop at the minimum delay.
          w.onopen = () => {
            stable = setTimeout(() => { if (ws === w && !stopped) { lost = false; tell('connection-restored'); tell('connect'); } }, 2000);
            resetAttempt = setTimeout(() => { if (ws === w) attempt = 0; }, 30000);
          };
          w.onmessage = e => { if (e.data === '{"v":1,"t":"changed"}') tell('changed'); else w.close(4002); };
          w.onerror = () => {};
          w.onclose = async e => {
            clearTimeout(stable); clearTimeout(resetAttempt);
            if (ws === w) ws = undefined;
            if (stopped) return;
            down();
            // A repeated 4408 inside 30s counts as an ordinary failure: normal backoff, no forced renew.
            const repeat4408 = e.code === 4408 && (t4408 = t4408.filter(t => Date.now() - t < 30000)).length > 0;
            if (e.code === 4408) t4408.push(Date.now());
            if (repeat4408) return backoff();
            if (e.code === 4401 || e.code === 4408) {
              try { const m = await send({ type: 'maintain', force: true }); if (m && m.signedOut === true) { status = 'idle'; return; } } catch { /* unavailable */ }
              if (e.code === 4408) return later(1000 + Math.random() * 1000);
            }
            if (e.code === 4429) { attempt = Math.max(attempt, 4); down(); return later(60000 + Math.random() * 60000); }
            backoff();
          };
        };
        connect();
        return () => { identityListeners.delete(listener); stopped = true; clearTimeout(timer); clearTimeout(stable); clearTimeout(resetAttempt); const w = ws; ws = undefined; if (w) { w.onclose = null; try { w.close(); } catch { /* already closed */ } } };
      },
      onProfileRevoked: () => {},
      profileRevoked: () => false,
      profileRead: () => '',
      profileWrite: () => {},
      profileClear: () => {},
      view: () => 0,
      setView: () => {},
      email: () => '',
      pendingLabel: () => '',
      assignmentState: () => 'unsupported',
      assignmentDismiss: () => {},
      googleLinkResult: () => '',
      firstPasskeyAvailable: () => false,
      extensionPopup: () => true,
      // The shared web adapter awaits this after every non-restore start, because Pages sign-in leaves through a navigation.
      // The popup's start() settles only after its own identity handoff has finished and has nothing to navigate to, so
      // there is nothing left to wait for. A failed start rejects before the adapter reaches this.
      waitForAuthNavigation: async () => {},
      extensionIntent: () => '',
      extensionCancel: () => {},
      extensionConnect: async () => 'expired',
      connectGoogle: async () => 'unavailable',
      ...Object.fromEntries(['assignmentPrepare', 'assignmentConfirm', 'assignmentReconcile', 'entryEdit', 'entryBin', 'entryRestore', 'entryDomains', 'addTotp', 'totpCode', 'connectGmail', 'disconnectGmail', 'gmailSourceStatus', 'signupEmail', 'firstPasskey', 'addPasskey', 'googleContinue', 'googleStart', 'protectionContinue', 'security'].map(n => [n, async () => { throw Error('unsupported'); }])),
    }),
  });
})();
