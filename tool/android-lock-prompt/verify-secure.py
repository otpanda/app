#!/usr/bin/env python3
"""Fail-closed verifier for tool/android-lock-secure-qualification.sh. Usage: verify-secure.py fixture.log EXPECT_API
SCOPE: real AppLockHost + real BiometricPrompt on a disposable emulator with a throwaway PIN, driven by the REAL NativeAppLock widget on the real engine (fixture entry, placeholder bearer).
NOT covered: fingerprint/face, real device, Google/Samsung providers, passkey ceremonies (a passkey start here is a failure), NativeRoot/session wiring."""
import importlib.util, os, re, sys
here = os.path.dirname(os.path.abspath(__file__))
sp = importlib.util.spec_from_file_location('vl', os.path.join(here, 'verify-log.py')); vl = importlib.util.module_from_spec(sp); sp.loader.exec_module(vl)
SCOPE = ('REAL AppLockHost/BiometricPrompt with a throwaway PIN on a disposable emulator, REAL NativeAppLock widget; not biometrics, not a real device, not passkey, not NativeRoot/session')
def marks(e, name): return [x for x in e if x['ev'] == 'mark' and x.get('name') == name]
def analyze(sc):
    errs, facts = [], []
    for name in ('secure_cancel', 'secure_grace_quick', 'secure_grace_expired'):
        e = sc.get(name)
        if not e: errs.append(f'{name}: scenario missing'); continue
        evs = [x['ev'] for x in e]
        for need in ('onCreate', 'host_ready', 'dart_loaded', 'dart_auto_wait', 'dart_auto_done', 'dart_settled'):
            if need not in evs: errs.append(f'{name}: no {need} (harness or Dart problem, not evidence)')
        if 'dart_recover_start' in evs: errs.append(f'{name}: fixture called recover() itself')
        if 'dart_channel_start' in evs or 'fake_begin' in evs: errs.append(f'{name}: a passkey ceremony started; the device was secure, so this must not fall back automatically')
        ld = next((x for x in e if x['ev'] == 'dart_loaded'), {})
        if ld and (ld.get('enabled') != 'true' or ld.get('locked') != 'true'): errs.append(f'{name}: not loaded enabled=true locked=true')
        v = [x for x in e if x['ev'] == 'dart_app_lock_verify' and x.get('phase') == 'start']
        p1 = marks(e, 'PROMPT_P1')
        if not p1 or p1[0].get('value') != 'yes': errs.append(f'{name}: the real OS prompt (title "Unlock OTPanda") was not on screen by itself before any user action')
        if marks(e, 'SHOT_FAIL'): errs.append(f'{name}: invalid screenshot capture')
        # The OS prompt is a secure system window: screencap is blank while it shows, so a shot is only demanded where no OS prompt is on screen.
        need = {'secure_cancel': 'C', 'secure_grace_quick': 'P2', 'secure_grace_expired': 'C'}[name]
        if not any(x.get('file', '').endswith(f'-{need}.png') and int(x.get('bytes', '0') or 0) > 2000 for x in marks(e, 'SHOT_OK')): errs.append(f'{name}: no positive PNG evidence at checkpoint {need} (app window with no OS prompt on top)')
        for x in marks(e, 'PROMPT_STILL_SHOWN'): errs.append(f'{name}: OS prompt still shown at checkpoint {x.get("label")}')
        if name != 'secure_grace_quick' and not marks(e, 'CHOICES_IN_UI'): errs.append(f'{name}: explicit unlock choices absent after cancel')
        if marks(e, 'CANCEL_FAILED'): errs.append(f'{name}: the OS prompt could not be dismissed by the scrim tap or the back gesture')
        sf = [x for x in e if x['ev'] == 'secure_flag']
        if [x.get('value') for x in sf if x.get('phase') == 'before'] != ['true'] or [x.get('value') for x in sf if x.get('phase') == 'after'] != ['false']: errs.append(f'{name}: debug capture secure-flag boundary missing')
        if marks(e, 'CANCEL_CONTROL_MISSING') and not marks(e, 'CANCEL_GONE'): errs.append(f'{name}: OS cancel control missing and prompt never went away')
        if marks(e, 'TIMEOUT_dart_auto_done') or marks(e, 'TIMEOUT_dart_auto_done2'): errs.append(f'{name}: actual completion timed out')
        focus = (marks(e, 'FOCUS_P1') or [{}])[0].get('value', '')
        if not any(x in focus.lower() for x in ('systemui', 'biometric', 'credential')):
            errs.append(f'{name}: prompt focus is not a system authentication window: {focus}')
        first_user = next((i for i, x in enumerate(e) if x['ev'] == 'mark' and x.get('name') in ('TAP_CANCEL', 'BACK_CANCEL', 'IME_HIDE', 'PIN_ENTERED', 'HOME')), len(e))
        if not v or next((i for i, x in enumerate(e) if x is v[0]), 10**9) > first_user: errs.append(f'{name}: first prompt request did not happen before any user action')
        p1pos = next((i for i,x in enumerate(e) if x['ev']=='mark' and x.get('name')=='PROMPT_P1'), 10**9)
        if p1pos >= first_user: errs.append(f'{name}: prompt evidence must precede user action')
        done = next((x for x in e if x['ev'] == 'dart_auto_done'), {})
        st = [x for x in e if x['ev'] == 'dart_settled']; g = st[0] if len(st) == 1 else {}
        if len(st) != 1: errs.append(f'{name}: no single dart_settled checkpoint')
        elif g.get('stable') != 'true' or g.get('resumed') != 'true': errs.append(f'{name}: settled checkpoint not stable/resumed, got {g}')
        if name == 'secure_cancel':
            if not (marks(e, 'TAP_CANCEL') or marks(e, 'BACK_CANCEL')) or not marks(e, 'CANCEL_GONE'): errs.append(f'{name}: no OS cancel action that made the prompt go away')
            if len(v) != 1: errs.append(f'{name}: expected exactly ONE prompt request (no re-prompt loop), got {len(v)}')
            res = [x for x in e if x['ev'] == 'dart_app_lock_verify' and x.get('phase') == 'done']
            if len(res) != 1 or (res[0].get('code') != 'not_verified' and res[0].get('result') != 'false'): errs.append(f'{name}: prompt must end as a cancel/failure (not_verified or false), got {res}')
            if done.get('failed') != 'true' or done.get('unavailable') != 'false' or done.get('passkeyAttempted') != 'false': errs.append(f'{name}: after cancel expected failed=true unavailable=false passkeyAttempted=false, got {done}')
            if g and (g.get('locked'), g.get('busy'), g.get('failed')) != ('true', 'false', 'true'): errs.append(f'{name}: settled must stay locked with explicit choices (failed=true), got {g}')
        else:
            if not marks(e, 'PIN_ENTERED'): errs.append(f'{name}: no PIN_ENTERED mark')
            ok = [x for x in e if x['ev'] == 'dart_app_lock_verify' and x.get('phase') == 'done' and x.get('result') == 'true']
            if len(ok) != 1: errs.append(f'{name}: the real OS prompt must return success once, got {ok}')
            if done.get('locked') != 'false' or done.get('verifies') != '1': errs.append(f'{name}: after PIN expected unlocked with exactly 1 prompt request, got {done}')
            if not marks(e, 'HOME') or not marks(e, 'RETURN'): errs.append(f'{name}: no HOME/RETURN marks')
            d2 = next((x for x in e if x['ev'] == 'dart_auto_done2'), {})
            p2 = marks(e, 'PROMPT_P2')
            if d2.get('returns') != '1': errs.append(f'{name}: the fixture did not see exactly one real leave-and-return, got {d2}')
            if name == 'secure_grace_quick':
                # Inside the one-minute grace: no new lock entry, no new prompt.
                if d2.get('verifies') != '1' or d2.get('locked') != 'false' or d2.get('busy') != 'false' or d2.get('failed') != 'false': errs.append(f'{name}: a quick return must stay unlocked with NO new prompt (verifies=1), got {d2}')
                if not p2 or p2[0].get('value') != 'no': errs.append(f'{name}: the OS prompt must NOT be on screen after a quick return')
                if marks(e, 'TAP_CANCEL') or marks(e, 'BACK_CANCEL'): errs.append(f'{name}: nothing should have needed cancelling')
                if len(v) != 1: errs.append(f'{name}: expected exactly 1 prompt request in total, got {len(v)}')
                if g and (g.get('locked'), g.get('busy')) != ('false', 'false'): errs.append(f'{name}: settled must be unlocked, got {g}')
            else:
                # More than a minute away: a new lock entry with exactly ONE new prompt.
                if d2.get('verifies') != '2' or d2.get('locked') != 'true' or d2.get('failed') != 'true': errs.append(f'{name}: after >60 s away expected a NEW lock entry with exactly ONE new prompt (verifies=2, then cancel -> failed), got {d2}')
                if not p2 or p2[0].get('value') != 'yes': errs.append(f'{name}: the second real OS prompt was not on screen after returning past the grace')
                if not (marks(e, 'TAP_CANCEL') or marks(e, 'BACK_CANCEL')) or not marks(e, 'CANCEL_GONE'): errs.append(f'{name}: no OS cancel action that made the second prompt go away')
                if len(v) != 2: errs.append(f'{name}: expected exactly 2 prompt requests in total, got {len(v)}')
        facts.append(f'{name}: cancel_actions={[ (x["name"], x.get("n")) for x in e if x["ev"]=="mark" and x.get("name") in ("IME_HIDE","TAP_CANCEL","TAP_NO_EFFECT","BACK_CANCEL","CANCEL_GONE")]} prompts={len(v)} outcomes={[x.get("result") or x.get("code") for x in e if x["ev"]=="dart_app_lock_verify" and x.get("phase")=="done"]} focus_p1={ (marks(e,"FOCUS_P1") or [{}])[0].get("value")}')
    return errs, facts
def main():
    path, api = sys.argv[1], sys.argv[2]
    txt = open(path, errors='replace').read(); errs = []
    if f'API={api}' not in txt: errs.append(f'API header missing or not {api}')
    if 'PINSET=OK' not in txt: errs.append('throwaway PIN readback failed; device was not secure, so this is a harness failure, not evidence')
    if 'CRASH=yes' in txt: errs.append('crash or ANR in the crash buffer')
    e2, facts = analyze(vl.parse(path)); errs += e2
    for f in facts: print('FACT', f)
    print('SCOPE', SCOPE)
    if errs:
        for e in errs: print('FAIL', e)
        sys.exit(1)
    print('PASS secure-lock auto unlock fixture, API', api, '; scope:', SCOPE)
if __name__ == '__main__': main()
