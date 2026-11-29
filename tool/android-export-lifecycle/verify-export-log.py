#!/usr/bin/env python3
"""Fail-closed verifier for the export lifecycle fixture log. Usage: verify-export-log.py fixture.log EXPECT_API
Env EXPECT_COMPLETION=1 (default): a passkey success that arrives with the app only `inactive` must complete (save once / show QR). Set 0 to only gate safety.
Safety gates (always): nothing is saved or rendered while the Dart lifecycle is not resumed; nothing is saved or rendered after the app was hidden/paused/detached during
the attempt; at most one save; no source cancel on a completed attempt.
SCOPE: the real MainActivity lifecycle, the real PasskeyHost and Credential Manager, the real ExportCodesPage, with a FIXTURE provider (SyntheticProviderService), a
FAKE entry source (no server, no seal) and a FAKE saver (no SAF chooser). Emulator. NOT Google Password Manager, Samsung, a physical phone, the sealed export, or SAF."""
import os, re, sys
SCEN = ['export_file_select', 'export_qr_select', 'export_file_home', 'export_file_back']
EV = re.compile(r'ev=(\w+)(.*)')
AWAY = {'hidden', 'paused', 'detached'}
BAD_FOCUS = re.compile(r'not_responding|anr|keyguard|launcher|systemui|statusbar|notification|null|^app\.otpanda', re.I)
def provider_focus(v):
    if not v or BAD_FOCUS.search(v): return False
    pkg, _, act = v.partition('/')
    if pkg == 'com.android.credentialmanager': return True
    return pkg == 'com.google.android.gms' and re.search(r'credential|identity|fido|passkey', act, re.I) is not None
def kv(s): return dict(re.findall(r'(\w+)=(\S*)', s))
def parse(path):
    sc, cur = {}, None
    for line in open(path, errors='replace'):
        line = line.rstrip('\n')
        m = re.match(r'== scenario (\w+)', line)
        if m: cur = m.group(1); sc[cur] = []; continue
        i = line.find('ev=')
        if cur is None or i < 0 or 'LOCKFX' not in line: continue
        m = EV.match(line[i:])
        if not m: continue
        d = kv(m.group(2)); d['ev'] = m.group(1)
        if d.get('scenario') in (None, cur): sc[cur].append(d)
    return sc
def idx(e, name, **k): return next((i for i, x in enumerate(e) if x['ev'] == name and all(x.get(a) == b for a, b in k.items())), None)
def mark(e, *names): return next((i for i, x in enumerate(e) if x['ev'] == 'mark' and x.get('name') in names), None)
def analyze(sc, expect_completion=True):
    errs, facts = [], []
    for name in SCEN:
        e = sc.get(name)
        if not e: errs.append(f'{name}: scenario missing'); continue
        evs = [x['ev'] for x in e]
        for need in ('export_host_ready', 'dart_tiles_ready', 'dart_tap_tile', 'dart_passkey_start', 'provider_begin_get'):
            if need not in evs: errs.append(f'{name}: no {need} (harness or provider problem, not evidence)')
        tt = next((x for x in e if x['ev'] == 'dart_tiles_ready'), {})
        if tt and tt.get('found', '').lower() != 'true': errs.append(f'{name}: tile not found in the real page')
        tp = next((x for x in e if x['ev'] == 'dart_tap_tile'), {})
        if tp and tp.get('hit', '').lower() != 'true': errs.append(f'{name}: tile tap did not hit')
        if evs.count('dart_passkey_start') != 1: errs.append(f'{name}: passkey_start count {evs.count("dart_passkey_start")} != 1')
        idle = mark(e, 'FOCUS_IDLE')
        if idle is None: errs.append(f'{name}: no idle focus evidence'); focus = ''
        else: focus = e[idle].get('value', '')
        if idle is not None and not provider_focus(focus): errs.append(f'{name}: focus is not a credential selector window ({focus})')
        if mark(e, 'ENTRY_VISIBLE') is None or next(x for x in e if x['ev'] == 'mark' and x.get('name') == 'ENTRY_VISIBLE').get('value') != 'yes':
            errs.append(f'{name}: the fixture provider entry was not visible in the selector')
        ps, pr = idx(e, 'dart_passkey_start'), idx(e, 'dart_passkey_return')
        saves = [x for x in e if x['ev'] == 'dart_save_called']
        qr_on = [x for x in e if x['ev'] == 'dart_qr_visible' and x.get('value') == '1']
        cancels = [x for x in e if x['ev'] == 'dart_source_cancel']
        # Safety, always: nothing saved or rendered unless Dart saw resumed at that moment.
        for x in saves + qr_on:
            if x.get('life') != 'resumed': errs.append(f'{name}: {x["ev"]} happened while Dart lifecycle was {x.get("life")}')
        if len(saves) > 1: errs.append(f'{name}: {len(saves)} saves')
        for x in e:
            if x['ev'] == 'dart_save_called' and x.get('bytes') in (None, '', '0'): errs.append(f'{name}: empty save')
        away_idx = [i for i, x in enumerate(e) if x['ev'] == 'dart_lifecycle' and x.get('state') in AWAY]
        first_away = away_idx[0] if away_idx else None
        for x in saves + qr_on:
            i = e.index(x)
            if first_away is not None and first_away < i and not any(y['ev'] == 'dart_tap_tile' for y in e[first_away:i]):
                # A new attempt after a leave is not part of these scenarios.
                errs.append(f'{name}: {x["ev"]} after the app was {e[first_away].get("state")}')
        states = [x.get('state') for x in e[(ps or 0):(pr if pr is not None else len(e))] if x['ev'] == 'dart_lifecycle']
        ret = e[pr] if pr is not None else {}
        nat = [x['ev'] for x in e if x['ev'] in ('onPause', 'onStop', 'onResume', 'onStart')]
        sheet_away = any(s in AWAY for s in states)
        if name in ('export_file_select', 'export_qr_select'):
            if idx(e, 'provider_selected') is None: errs.append(f'{name}: provider entry was never selected')
            if ret.get('value') != 'ok': errs.append(f'{name}: passkey_return value={ret.get("value")}')
            if sheet_away:
                msg = f'{name}: the passkey sheet took the app to {",".join(s for s in states if s in AWAY)}; the page cancelled and the result was discarded (user returns to the picker)'
                (errs if expect_completion else facts).append(msg)
                if saves or qr_on: errs.append(f'{name}: output after the app left')
            else:
                if name == 'export_file_select':
                    if len(saves) != 1: errs.append(f'{name}: expected exactly one save after passkey success, got {len(saves)}')
                    elif saves[0].get('file') != 'otpanda-aegis.json': errs.append(f'{name}: wrong file {saves[0].get("file")}')
                    if qr_on: errs.append(f'{name}: QR shown in a file export')
                else:
                    if not qr_on: errs.append(f'{name}: no QR after passkey success')
                    if saves: errs.append(f'{name}: file saved in a QR export')
                if cancels: errs.append(f'{name}: source cancelled on a completed attempt')
        elif name == 'export_file_home':
            if mark(e, 'HOME') is None: errs.append(f'{name}: no HOME mark')
            if not away_idx: errs.append(f'{name}: Dart never saw hidden/paused after HOME')
            if saves or qr_on: errs.append(f'{name}: output after HOME')
            if not any(x['ev'] == 'dart_lifecycle' and x.get('state') == 'resumed' and mark(e, 'RETURN') is not None and i > mark(e, 'RETURN') for i, x in enumerate(e)):
                errs.append(f'{name}: Dart never saw resumed after RETURN')
        elif name == 'export_file_back':
            if mark(e, 'BACK') is None: errs.append(f'{name}: no BACK mark')
            if ret.get('value') != 'cancelled': errs.append(f'{name}: passkey_return value={ret.get("value")} (expected cancelled)')
            if saves or qr_on: errs.append(f'{name}: output after cancel')
        facts.append(f'{name}: selector_focus={"yes" if provider_focus(focus) else "NO"} focus={focus} dart_states_during_passkey={",".join(states) or "none"} '
                     f'passkey_return={ret.get("value", "none")} return_life={ret.get("life", "n/a")} saves={len(saves)} qr_shown={len(qr_on)} source_cancels={len(cancels)} native={",".join(nat)}')
    return errs, facts
def main():
    path, api = sys.argv[1], sys.argv[2]
    txt = open(path, errors='replace').read()
    errs = []
    if f'API={api}' not in txt: errs.append(f'log header lacks API={api}')
    if 'ENABLE=OK' not in txt: errs.append('provider enablement not confirmed')
    if 'PROVIDER_REJECTED=yes' in txt: errs.append('framework rejected the fixture provider (harness failure)')
    if 'CRASH=yes' in txt: errs.append('crash or ANR logged')
    e2, facts = analyze(parse(path), os.environ.get('EXPECT_COMPLETION', '1') != '0')
    errs += e2
    for f in facts: print('FACT', f)
    if errs:
        for x in errs: print('FAIL', x)
        sys.exit(1)
    print('PASS export lifecycle fixture. SCOPE: real MainActivity lifecycle + real PasskeyHost/Credential Manager + real ExportCodesPage with a FIXTURE provider, FAKE entry source and FAKE saver on an emulator; not Google/Samsung providers, not a physical phone, not the sealed export, not SAF.')
if __name__ == '__main__': main()
