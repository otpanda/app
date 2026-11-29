#!/usr/bin/env python3
"""Positive and negative tests for verify-export-log.py with SYNTHETIC log text (no device, not OS evidence)."""
import os, subprocess, sys, tempfile
H = os.path.dirname(os.path.abspath(__file__))
CM = 'com.android.credentialmanager/com.android.credentialmanager.CredentialSelectorActivity'
def L(e, s, **k): return f'I LOCKFX : ev={e} t=0 scenario={s} pid=1 ' + ' '.join(f'{a}={b}' for a, b in k.items())
def P(e, **k): return f'I LOCKFX : ev={e} ' + ' '.join(f'{a}={b}' for a, b in k.items())
def M(s, n, **k): return L('mark', s, name=n, **k)
def base(s, tile):
    return [f'== scenario {s}', L('export_host_ready', s), L('dart_tiles_ready', s, tile=tile, found='true', life='resumed'), L('dart_tap_tile', s, tile=tile, hit='true', life='resumed'),
            L('dart_passkey_start', s, n=1, life='resumed'), P('provider_begin_get', options=1), M(s, 'FOCUS_IDLE', value=CM), M(s, 'ENTRY_VISIBLE', value='yes')]
def life(s, st): return L('dart_lifecycle', s, state=st, life=st)
def select(s, away, tile_qr=False, ret_life='resumed', out=True):
    r = base(s, 'Google Authenticator' if tile_qr else 'Aegis') + [M(s, 'TAP_ENTRY'), P('provider_selected'), L('onPause', s)]
    r.append(life(s, 'inactive'))
    if away: r += [L('onStop', s), life(s, 'hidden'), life(s, 'paused')]
    r += [L('dart_passkey_return', s, n=1, value='ok', life=ret_life if not away else 'paused')]
    r += [L('onResume', s), life(s, 'resumed')]
    if out and not away:
        r += [L('dart_qr_visible', s, value=1, life='resumed')] if tile_qr else [L('dart_save_called', s, n=1, file='otpanda-aegis.json', bytes=10, life='resumed')]
    return r
def home(s):
    r = base(s, 'Aegis') + [M(s, 'HOME'), life(s, 'inactive'), life(s, 'hidden'), life(s, 'paused'), M(s, 'RETURN'), life(s, 'resumed')]
    return r
def back(s):
    return base(s, 'Aegis') + [M(s, 'BACK'), L('dart_passkey_return', s, n=1, value='cancelled', life='resumed')]
def log(parts): return ['API=34', 'ENABLE=OK'] + [x for p in parts for x in p]
def run(lines, env=None):
    with tempfile.NamedTemporaryFile('w', suffix='.log', delete=False) as f: f.write('\n'.join(lines) + '\n'); p = f.name
    e = dict(os.environ); e.update(env or {})
    r = subprocess.run([sys.executable, os.path.join(H, 'verify-export-log.py'), p, '34'], capture_output=True, text=True, env=e)
    os.unlink(p); return r.returncode, r.stdout
good = lambda: [select('export_file_select', False), select('export_qr_select', False, True), home('export_file_home'), back('export_file_back')]
n = 0
def case(name, lines, want, env=None, needle=None):
    global n
    rc, out = run(lines, env); n += 1
    ok = (rc == 0) == want and (needle is None or needle in out)
    print(('ok  ' if ok else 'FAIL'), name)
    if not ok: print(out); sys.exit(1)
case('good', log(good()), True)
g = good(); g[0] = select('export_file_select', True)
case('sheet takes app away: fails when completion expected', log(g), False, needle='sheet took the app')
case('sheet takes app away: safety only passes', log(g), True, {'EXPECT_COMPLETION': '0'})
g = good(); g[0] = [x for x in g[0] if 'dart_save_called' not in x]
case('no save after passkey success fails', log(g), False, needle='expected exactly one save')
g = good(); g[0] = [x.replace('life=resumed', 'life=inactive') if 'dart_save_called' in x else x for x in g[0]]
case('save while inactive fails', log(g), False, needle='while Dart lifecycle was inactive')
g = good(); g[0] = g[0] + [L('dart_save_called', 'export_file_select', n=2, file='otpanda-aegis.json', bytes=10, life='resumed')]
case('two saves fail', log(g), False, needle='saves')
g = good(); g[2] = g[2] + [L('dart_save_called', 'export_file_home', n=1, file='otpanda-aegis.json', bytes=10, life='resumed')]
case('save after HOME fails', log(g), False, needle='after HOME')
g = good(); g[1] = [x for x in g[1] if 'dart_qr_visible' not in x]
case('no QR fails', log(g), False, needle='no QR')
g = good(); g[3] = [x.replace('value=cancelled', 'value=ok') for x in g[3]]
case('back must cancel', log(g), False, needle='expected cancelled')
g = good(); g[0] = [x.replace('value=' + CM, 'value=app.otpanda/x') if 'FOCUS_IDLE' in x else x for x in g[0]]
case('app focus is not a selector', log(g), False, needle='not a credential selector')
case('missing scenario', log(good()[:3]), False, needle='scenario missing')
g = good(); g[0] = g[0] + [L('dart_source_cancel', 'export_file_select', n=1, life='resumed')]
case('source cancel on completed attempt fails', log(g), False, needle='source cancelled')
print(f'PASS selftest ({n} cases, synthetic input, not OS evidence)')
