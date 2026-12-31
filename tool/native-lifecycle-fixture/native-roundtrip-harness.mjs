import {spawnSync} from 'node:child_process';
// Local, synthetic-only API for the Android Keystore round-trip test.
// Runs the real auth-only Worker (src/auth-only-worker.js) in Miniflare with a
// real D1 (SQLite) and the repo's migrations, and exposes it on 127.0.0.1.
// The emulator reaches it through `adb reverse tcp:PORT tcp:PORT`.
// Nothing here talks to production, to Google, or to any real account.
//
//   node tool/native-roundtrip-harness.mjs [--port 8787]
//
// Control endpoints (harness only, never part of the Worker):
//   POST /__harness/seed          -> {ownerId, entryId, sourceId, code}
//   POST /__harness/mint {challenge} -> {code}   (stands in for the browser leg)
//   GET  /__harness/entry?id=...  -> {label, account}
//   GET  /__harness/devices       -> {devices:[{deviceId, clientKind, revoked}]}
//   POST /__harness/expire-access -> {expired}   (lifecycle test control)
//        Expires every android access handle IN D1, so the Worker rejects the
//        bearer the client still believes is valid. This is a D1 state edit,
//        NOT a real 5 minute wait and NOT a Worker clock change.
//   POST /__harness/revoke-device -> {revoked}    (lifecycle test control)
//        Sets revoked_at on every android device session in D1, as a blocked
//        or revoked enrollment would look to the Worker. Synthetic only.
//   POST /__harness/successor-outage {pid} -> blocks synthetic backend only after the witnessed restart
//   GET  /__harness/health        -> {ok:true}
//   POST /__harness/throttle-reads {count} -> {throttled}
//        Refuses the next `count` authenticated reads with 429 and a Retry-After,
//        which is what the api's shared read budget does to a sign-in burst in
//        production. Synthetic only: no real budget is touched.
//   Env OTPANDA_THROTTLE_READS=n arms the same refusal at startup, so a whole
//   qualification run can prove the device recovers from it.
import {Miniflare, convertV4MiniflareOptions} from 'miniflare';
import * as esbuild from 'esbuild';
import {readFileSync, readdirSync} from 'node:fs';
import {createServer} from 'node:http';
import {fileURLToPath} from 'node:url';
import {dirname, join} from 'node:path';
import {AccountIdentityService} from '../src/account-identity.js';
import {PasskeySignupService} from '../src/passkey-signup.js';
import {DeviceSessionService} from '../src/device-sessions.js';
import {NativeSessionService, NATIVE_REDIRECT} from '../src/native-sessions.js';
import {androidOriginsFromFingerprints} from '../src/native-http.js';
import {SourceEntryStore} from '../src/source-entries.js';
import {CodeCipher} from '../src/code-cipher.js';
import {SeedCipher} from '../src/seed-cipher.js';
import {TotpSeedStore} from '../src/totp-seeds.js';
import {base64urlEncode} from '../src/tokens.js';
import {authenticator} from '../test/passkey-fixture.js';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const arg = (n, d) => { const i = process.argv.indexOf('--' + n); return i > 0 ? process.argv[i + 1] : d; };
const PORT = Number(arg('port', '8787'));
const logoutQualification = process.argv.includes('--logout-qualification');
const preflightOnly = logoutQualification && process.argv.includes('--fixture-preflight');
const checker = process.env.OTPANDA_LOGOUT_CHECKER;
const guest = process.env.OTPANDA_LOGOUT_DEVICE;
if (logoutQualification && !preflightOnly && (!checker || !/^emulator-[0-9]+$/.test(guest ?? ''))) throw new Error('fixture isolation witness is required');
const witnessedPhases = new Set();
// Reads refused with 429 + Retry-After before they reach the Worker. Armed by env
// for a whole run, or by POST /__harness/throttle-reads mid-run.
let throttleReads = Math.max(0, Math.min(100, Number(process.env.OTPANDA_THROTTLE_READS ?? 0) || 0));
const syntheticTotpDigitReads = new Set(['/v1/manage/totp-code', '/v1/manage/totp-codes']);
let latestWitness = null, lastWitnessPid = null;
let qualificationPasskey, assertionCounter = 0, qualificationBaseline, qualificationGrantBoundary;
let qualificationBackendUnavailable = false;
let qualificationHoldQueuedWork = false, qualificationLogoutRequests = 0;
const queuedMetadataWrites = new Set(['/v1/manage/entry/rename', '/v1/manage/entry/account', '/v1/manage/workspace/metadata']);
const qualificationChallenges = new Map();
const config = JSON.parse(readFileSync(join(root, 'wrangler.jsonc'), 'utf8').replace(/^\s*\/\/.*$/gm, ''));
// This identifier belongs only to this loopback process. Do not import
// the deployment fingerprint as the local native sign-in identity.
const fixtureFingerprint = logoutQualification
  ? Array.from(crypto.getRandomValues(new Uint8Array(32)),
    n => n.toString(16).padStart(2, '0').toUpperCase()).join(':')
  : null;
const [fixtureAndroidOrigin] = androidOriginsFromFingerprints(fixtureFingerprint ? [fixtureFingerprint] : []);
if (fixtureAndroidOrigin) {
  const configuredFingerprints = String(config.vars?.NATIVE_ASSET_FINGERPRINTS ?? '')
    .split(',').map(value => value.trim()).filter(Boolean);
  if (androidOriginsFromFingerprints(configuredFingerprints).includes(fixtureAndroidOrigin))
    throw new Error('Fixture identity must not match a deployment identity');
}

// Apply migrations in order. A statement ends at ';' at a line end, except
// CREATE TRIGGER, which runs to its closing END;
function migrationStatements() {
  const out = [];
  for (const f of readdirSync(join(root, 'migrations')).filter(n => n.endsWith('.sql')).sort()) {
    let cur = '', trigger = false;
    for (const line of readFileSync(join(root, 'migrations', f), 'utf8').split('\n')) {
      if (/^\s*--/.test(line)) continue;
      cur += line + '\n';
      if (/^\s*CREATE\s+(TEMP\s+|TEMPORARY\s+)?TRIGGER\b/i.test(line)) trigger = true;
      const done = trigger ? /^\s*END\s*;\s*$/i.test(line) : /;\s*$/.test(line);
      if (done) { if (cur.trim()) out.push(cur.trim()); cur = ''; trigger = false; }
    }
    if (cur.trim()) out.push(cur.trim());
  }
  return out;
}

const bundle = await esbuild.build({
  entryPoints: [join(root, 'src/auth-only-worker.js')], bundle: true, format: 'esm',
  platform: 'browser', write: false,
});
const keyBytes = new Uint8Array(32).fill(11);
const options = await convertV4MiniflareOptions({
  modules: true, script: bundle.outputFiles[0].text,
  compatibilityDate: config.compatibility_date, compatibilityFlags: ['nodejs_compat'],
  d1Databases: ['DB'],
  durableObjects: {REALTIME_HUB: {className: 'RealtimeHub', useSQLite: true}},
  bindings: {
    ...config.vars,
    ACTIVE_KEY_ID: 'synthetic',
    ENCRYPTION_KEYRING: JSON.stringify([{id: 'synthetic', key: Buffer.from(keyBytes).toString('base64url')}]),
    NATIVE_AUTH_ENABLED: '1',
    // Only the isolated logout qualification uses the disposable origin.
    ...(fixtureFingerprint ? {NATIVE_ASSET_FINGERPRINTS: fixtureFingerprint} : {}),
    GOOGLE_CLIENT_SECRET: 'synthetic', BREVO_API_KEY: 'synthetic',
  },
  ratelimits: Object.fromEntries((config.ratelimits ?? []).map(({name, ...o}) => [name, {...o, simple: {limit: 10000, period: 60}}])),
});
options.workers[0].dev.outboundService = {type: 'fetcher', handler: async () => { throw Error('Unexpected outbound request'); }};
const mf = new Miniflare(options);
const db = await mf.getD1Database('DB');
for (const sql of migrationStatements()) await db.prepare(sql).run();

const clock = () => Date.now();
let seeded;
async function seed() {
  if (seeded) return seeded;
  const now = Date.now(), a = authenticator();
  if (logoutQualification) qualificationPasskey = a;
  const signup = new PasskeySignupService(db, {clock}), identity = new AccountIdentityService(db, {clock});
  const ec = await identity.issueEmailChallenge({purpose: 'signup-email', email: 'alex@example.test'});
  const b = await signup.begin({email: 'alex@example.test', emailToken: ec.token, binding: 'harness'});
  const account = await signup.finish({token: b.token, binding: 'harness', response: a.registration({expected: b.options.challenge})});
  const sessions = new DeviceSessionService(db, {clock});
  const web = await sessions.issue({proof: {...account, verifiedAt: now, purpose: 'authenticate'}, clientKind: 'web'});
  const key = await crypto.subtle.importKey('raw', keyBytes, {name: 'AES-GCM'}, false, ['encrypt', 'decrypt']);
  const store = new SourceEntryStore(db, new CodeCipher({keys: new Map([['synthetic', key]]), activeKeyId: 'synthetic'}));
  const source = await store.createSource(account.ownerId, 'sms', 'Fictional phone', now);
  const entry = await store.createEntry(account.ownerId, 'fictional', 'Fictional service', now, {accountName: 'alex@example.test'});
  await store.receive(account.ownerId, {sourceId: source, eventId: 'seed-code', code: '123456', receivedAt: now, expiresAt: now + 3600000});
  await store.confirm(account.ownerId, source, 'seed-code', entry, now);
  let totpEntry;
  if (logoutQualification) {
    totpEntry = 'synthetic-logout-totp';
    await db.prepare("INSERT OR IGNORE INTO services(service_id,name) VALUES('custom-totp','Synthetic authenticator')").run();
    await db.prepare('INSERT INTO entries(entry_id,owner_id,service_id,label,created_at) VALUES(?,?,?,?,?)')
      .bind(totpEntry, account.ownerId, 'custom-totp', 'Fictional authenticator', now).run();
    const seeds = new TotpSeedStore(db, new SeedCipher({keys: new Map([['synthetic', key]]), activeKeyId: 'synthetic'}));
    await seeds.putSeed(account.ownerId, totpEntry, {secret: new Uint8Array(20).fill(42), algorithm: 'SHA-1', digits: 6, period: 30}, now);
  }
  seeded = {ownerId: account.ownerId, entryId: entry, sourceId: source, code: '123456', webDeviceId: web.deviceId, totpEntry};
  return seeded;
}

async function fixtureAssertion(challenge, purpose) {
  const signIn = purpose === 'sign-in';
  const assertion = qualificationPasskey.assertion({expected: challenge, counter: ++assertionCounter,
    // The native-only Worker rejects the authenticator helper's default web
    // origin. Leave the separate seed step-up on its existing route/origin.
    ...(signIn ? {origin: fixtureAndroidOrigin} : {})});
  if (signIn) assertion.response.userHandle = Buffer.from((await seed()).ownerId).toString('base64url');
  return assertion;
}

const json = (res, status, body, headers = {}) => { res.writeHead(status, {'content-type': 'application/json', ...headers}); res.end(JSON.stringify(body)); };
const readBody = async req => { const p = []; for await (const c of req) p.push(c); return Buffer.concat(p); };

const server = createServer(async (req, res) => {
  try {
    const u = new URL(req.url, 'http://127.0.0.1');
    if (logoutQualification && u.pathname === '/__harness/launch-witness' && req.method === 'POST') {
      if (preflightOnly) return json(res, 409, {error: 'no_installed_emulator'});
      const {phase, pid} = JSON.parse((await readBody(req)).toString());
      // 'fresh' is a first phase of its own: a fresh install through sign-in that
      // proves the automatic setup, so it carries no prerequisite on cleanup.
      const known = ['cleanup','recover','restart','resume','fresh'];
      if (!known.includes(phase) || !Number.isSafeInteger(pid) || pid < 1 || witnessedPhases.has(phase) || latestWitness != null || lastWitnessPid === pid ||
          (!['cleanup','fresh'].includes(phase) && !witnessedPhases.has('cleanup')) ||
          (phase === 'resume' && (!witnessedPhases.has('restart') || qualificationGrantBoundary == null)))
        return json(res, 409, {error: 'phase_not_expected'});
      const check = spawnSync('bash', [checker, guest, String(pid)], {stdio:'ignore', timeout:10000});
      if (check.status !== 0) { console.log('LOGOUT_FIXTURE launch isolation verification failed'); return json(res, 503, {error:'guest_isolation'}); }
      latestWitness = {phase,pid}; lastWitnessPid = pid; witnessedPhases.add(phase);
      console.log(`LOGOUT_FIXTURE launch isolation verified: ${phase}`);
      return json(res, 200, {isolated:true});
    }
    if (logoutQualification && u.pathname === '/__harness/finish-witness' && req.method === 'POST') {
      const {phase, pid} = JSON.parse((await readBody(req)).toString());
      if (preflightOnly || latestWitness == null || phase !== latestWitness.phase || pid !== latestWitness.pid)
        return json(res, 409, {error:'no_matching_launch'});
      const check = spawnSync('bash', [checker, guest, String(pid)], {stdio:'ignore', timeout:10000});
      latestWitness = null;
      if (check.status !== 0) { console.log('LOGOUT_FIXTURE finish isolation verification failed'); return json(res, 503, {error:'guest_isolation'}); }
      console.log(`LOGOUT_FIXTURE finish isolation verified: ${phase}`);
      return json(res, 200, {isolated:true});
    }
    if (logoutQualification && !preflightOnly && latestWitness == null && u.pathname !== '/__harness/health')
      return json(res, 503, {error:'no_launch_isolation_evidence'});
    if (qualificationBackendUnavailable)
      return json(res, 503, {error:'disposable_backend_unavailable'});
    // No server-issued authenticator digits can reach the fresh process, even
    // before the later full outage. This does not block SMS or seed sync.
    const freshPhase = latestWitness?.phase === 'restart' || latestWitness?.phase === 'resume';
    if (logoutQualification && freshPhase && syntheticTotpDigitReads.has(u.pathname))
      return json(res, 503, {error:'disposable_totp_digits_unavailable'});
    if (logoutQualification && u.pathname === '/__harness/successor-outage' && req.method === 'POST') {
      const {pid} = JSON.parse((await readBody(req)).toString());
      if (qualificationBackendUnavailable || preflightOnly || !freshPhase || pid !== latestWitness.pid)
        return json(res, 409, {error:'no_matching_successor'});
      qualificationBackendUnavailable = true;
      console.log('LOGOUT_FIXTURE successor backend unavailable');
      return json(res, 200, {unavailable:true});
    }
    if (logoutQualification && u.pathname === '/__harness/hold-queued-work' && req.method === 'POST') {
      const {pid} = JSON.parse((await readBody(req)).toString());
      if (preflightOnly || qualificationHoldQueuedWork || latestWitness?.phase !== 'cleanup' || pid !== latestWitness.pid || qualificationBaseline == null)
        return json(res, 409, {error:'no_matching_cleanup'});
      qualificationHoldQueuedWork = true;
      console.log('LOGOUT_FIXTURE holding synthetic queued metadata');
      return json(res, 200, {held:true});
    }
    if (u.pathname.startsWith('/__harness/')) {
      if (u.pathname === '/__harness/health') return json(res, 200, {ok: true});
      if (u.pathname === '/__harness/throttle-reads' && req.method === 'POST') {
        const b = JSON.parse((await readBody(req)) || '{}');
        throttleReads = Math.max(0, Math.min(100, Number(b.count) || 0));
        return json(res, 200, {throttled: throttleReads});
      }
      if (u.pathname === '/__harness/seed' && req.method === 'POST') {
        const s = await seed(); return json(res, 200, {ownerId: s.ownerId, entryId: s.entryId, sourceId: s.sourceId, code: s.code, ...(logoutQualification ? {totpEntry: s.totpEntry} : {})});
      }
      if (u.pathname === '/__harness/mint' && req.method === 'POST') {
        const s = await seed(), {challenge} = JSON.parse((await readBody(req)).toString());
        const m = await new NativeSessionService(db, {clock}).mint({sourceDeviceId: s.webDeviceId, challenge, redirectUri: NATIVE_REDIRECT});
        return m ? json(res, 200, {code: m.code}) : json(res, 400, {error: 'mint_refused'});
      }
      if (logoutQualification && u.pathname === '/__harness/logout-assertion' && req.method === 'POST') {
        const {challenge} = JSON.parse((await readBody(req)).toString());
        const purpose = typeof challenge === 'string' && qualificationChallenges.get(challenge);
        // A passkey sign-in assertion is served for the phases that actually sign
        // in through the app: the restart phase and the fresh first phase.
        if (!purpose || !qualificationPasskey || (purpose === 'sign-in' && latestWitness?.phase !== 'restart' && latestWitness?.phase !== 'fresh'))
          return json(res, 400, {error: 'not_fixture_assertion'});
        qualificationChallenges.delete(challenge);
        const assertion = await fixtureAssertion(challenge, purpose);
        console.log(`LOGOUT_FIXTURE served one issued ${purpose} assertion`);
        return json(res, 200, {assertion});
      }
      if (logoutQualification && u.pathname === '/__harness/grant-boundary') {
        if (!preflightOnly && req.method === 'POST' && latestWitness?.phase === 'restart' && qualificationGrantBoundary == null) {
          const {deviceId, keyId} = JSON.parse((await readBody(req)).toString());
          if (typeof deviceId !== 'string' || !/^[A-Za-z0-9_-]{12}$/.test(deviceId) ||
              typeof keyId !== 'string' || !/^[0-9a-f]{32}$/.test(keyId) || deviceId === qualificationBaseline?.device)
            return json(res, 400, {error: 'invalid_grant_boundary'});
          qualificationGrantBoundary = {deviceId, keyId};
          return json(res, 200, {recorded: true});
        }
        if (!preflightOnly && req.method === 'GET' && latestWitness?.phase === 'resume' && qualificationGrantBoundary != null)
          return json(res, 200, qualificationGrantBoundary);
        return json(res, 409, {error: 'no_matching_grant_boundary'});
      }
      if (logoutQualification && u.pathname === '/__harness/logout-baseline') {
        if (req.method === 'POST') {
          if (qualificationBaseline != null) return json(res, 409, {error: 'baseline_already_recorded'});
          if (!preflightOnly && latestWitness?.phase !== 'cleanup') return json(res, 409, {error: 'baseline_phase'});
          const {device, namespace, epoch, oldPath} = JSON.parse((await readBody(req)).toString());
          const oldFile = typeof oldPath === 'string' && /^\/data\/(?:user\/[0-9]+|data)\/app\.otpanda\/no_backup\/otpanda-workspace-v1\/([0-9a-f]{64})\.db$/.exec(oldPath);
          if (!/^[A-Za-z0-9_-]{12}$/.test(device ?? '') || !/^ws-[0-9a-f]{48}$/.test(namespace ?? '') || !Number.isSafeInteger(epoch) ||
              !oldFile || oldFile[0] !== oldPath || namespace !== 'ws-' + oldFile[1].slice(0, 48))
            return json(res, 400, {error: 'baseline_shape'});
          const s = await seed();
          const row = await db.prepare("SELECT device_id FROM device_sessions WHERE device_id=? AND owner_id=? AND client_kind='android'").bind(device, s.ownerId).first();
          if (!row) return json(res, 400, {error: 'fixture_device_required'});
          // Synthetic readback only; the fixture never removes a path supplied
          // by Dart or uses this path for any server filesystem operation.
          qualificationBaseline = {device, namespace, epoch, oldPath};
        }
        if (qualificationBaseline == null) return json(res, 404, {});
        const receipt = await db.prepare('SELECT device_id FROM native_logout_receipts WHERE device_id=?').bind(qualificationBaseline.device).first();
        return json(res, 200, {...qualificationBaseline, confirmed: receipt != null, logoutRequests: qualificationLogoutRequests});
      }
      if (u.pathname === '/__harness/entry') {
        const r = await db.prepare('SELECT label, account_name FROM entries WHERE entry_id=?').bind(u.searchParams.get('id')).first();
        return json(res, r ? 200 : 404, r ? {label: r.label, account: r.account_name} : {});
      }
      if (u.pathname === '/__harness/devices') {
        const rows = (await db.prepare("SELECT device_id, client_kind, revoked_at FROM device_sessions WHERE client_kind='android'").all()).results;
        return json(res, 200, {devices: rows.map(r => ({deviceId: r.device_id, clientKind: r.client_kind, revoked: r.revoked_at != null}))});
      }
      if (u.pathname === '/__harness/expire-access' && req.method === 'POST') {
        const {deviceId} = JSON.parse((await readBody(req)).toString());
        if(typeof deviceId !== 'string') return json(res,400,{error:'device'});
        const r = await db.prepare("UPDATE device_access_handles SET expires_at=created_at+1 WHERE device_id=? AND device_id IN (SELECT device_id FROM device_sessions WHERE client_kind='android')").bind(deviceId).run();
        return json(res, 200, {expired: r.meta.changes});
      }
      if (u.pathname === '/__harness/revoke-device' && req.method === 'POST') {
        const {deviceId} = JSON.parse((await readBody(req)).toString());
        if(typeof deviceId !== 'string') return json(res,400,{error:'device'});
        const r = await db.prepare("UPDATE device_sessions SET revoked_at=?1 WHERE client_kind='android' AND device_id=?2 AND revoked_at IS NULL").bind(Date.now(),deviceId).run();
        return json(res, 200, {revoked: r.meta.changes});
      }
      return json(res, 404, {});
    }
    const body = await readBody(req);
    // Every seed-sync refusal so far has been invisible from the log: name the request shape
    // (key names only, never a token or a signature) and the status the api answered with.
    const seedSyncPath = u.pathname.startsWith('/v1/manage/seed-sync/');
    if (seedSyncPath) {
      let keys = '?';
      try { const parsed = JSON.parse(body.toString()); keys = parsed && typeof parsed === 'object' ? Object.keys(parsed).sort().join(',') : typeof parsed; }
      catch { keys = body.length ? 'unparsed' : 'empty'; }
      console.log('SEEDSYNC ' + req.method + ' ' + u.pathname + ' ct=' + (req.headers['content-type'] || '') + ' len=' + body.length + ' keys=' + keys);
    }
    if (qualificationHoldQueuedWork && latestWitness?.phase === 'cleanup' && req.method === 'POST' && queuedMetadataWrites.has(u.pathname))
      return json(res, 503, {error:'disposable_metadata_unavailable'});
    if (logoutQualification && u.pathname === '/auth/native/logout' && req.method === 'POST') qualificationLogoutRequests++;
    if (qualificationBackendUnavailable)
      return json(res, 503, {error:'disposable_backend_unavailable'});
    if (throttleReads > 0 && req.method === 'GET' && u.pathname.startsWith('/v1/manage/')) {
      throttleReads--;
      console.log('THROTTLED ' + u.pathname + ' remaining=' + throttleReads);
      return json(res, 429, {error: 'busy'}, {'retry-after': '1'});
    }
    const headers = {...req.headers, 'CF-Connecting-IP': '192.0.2.50'};
    delete headers.host;
    const r = await mf.dispatchFetch('https://otpanda-api.abrahammurciano.workers.dev' + u.pathname + u.search, {
      method: req.method, headers, ...(body.length ? {body} : {}),
      cf: {colo: 'LHR', httpProtocol: 'HTTP/2', tlsVersion: 'TLSv1.3'}, redirect: 'manual',
    });
    const response = Buffer.from(await r.arrayBuffer());
    if (seedSyncPath) console.log('SEEDSYNC-RES ' + u.pathname + ' -> ' + r.status);
    // Requests already in flight must not return a usable reply after the cut.
    if (qualificationBackendUnavailable)
      return json(res, 503, {error:'disposable_backend_unavailable'});
    if (logoutQualification && r.ok) {
      const purpose = u.pathname === '/v1/manage/seed-sync/stepup-begin' ? 'step-up'
        : u.pathname === '/auth/native/passkey/begin' && (latestWitness?.phase === 'restart' || latestWitness?.phase === 'fresh') ? 'sign-in' : null;
      if (purpose) {
        const challenge = JSON.parse(response.toString()).options?.challenge;
        if (typeof challenge === 'string' && qualificationChallenges.size < 16) qualificationChallenges.set(challenge, purpose);
      }
    }
    res.writeHead(r.status, {...Object.fromEntries(r.headers), 'set-cookie': r.headers.getSetCookie()});
    res.end(response);
  } catch (e) { console.error('HARNESS request failed', e instanceof SyntaxError ? 'SyntaxError' : 'Error'); json(res, 500, {error: 'harness'}); }
});
await new Promise(r => server.listen(PORT, '127.0.0.1', r));
console.log('READY ' + PORT);
const stop = async () => { server.close(); await mf.dispose(); process.exit(0); };
process.on('SIGINT', stop); process.on('SIGTERM', stop);
