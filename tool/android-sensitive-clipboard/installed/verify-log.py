#!/usr/bin/env python3
"""Fail-closed verifier for the installed sensitive-clipboard fixture evidence.
Usage: verify-log.py fixture.log EXPECT_API FLAVOR evidence_dir
Exit 0 only when every asserted step produced its evidence.
SCOPE: the real SensitiveClipboardHost as registered by the real MainActivity, driven over the real engine
channel by the app's own copySensitive, on one emulator API level and one store flavor, reading the system
ClipboardManager back: exact synthetic text and the android.content.extra.IS_SENSITIVE description extra.
NOT claimed: that any keyboard, clipboard UI or OEM actually hides the preview, hardware, release builds,
web/desktop/iOS (plain copies there)."""
import glob, os, re, sys
LOG = re.compile(r'ev=log name=(\w+)(.*)')
def kv(s): return dict(re.findall(r'(\w+)=(\S*)', s))
def main():
    path, api, flavor, outdir = sys.argv[1:5]
    text = open(path, errors='replace').read()
    errs = []
    if f'API={api}\n' not in text: errs.append(f'emulator API not {api}')
    if f'FLAVOR={flavor}\n' not in text: errs.append(f'flavor not {flavor}')
    if 'system_focus=yes' not in text: errs.append('system never reported the fixture as the focused window')
    logs = []
    for line in text.splitlines():
        m = LOG.search(line)
        if m:
            d = kv(m.group(2)); d['name'] = m.group(1); logs.append(d)
    def one(name, **want):
        rows = [d for d in logs if d['name'] == name and all(d.get(k) == str(v) for k, v in want.items())]
        return rows
    if not one('scenario_start', scenario='clipboard'): errs.append('fixture never started')
    if not one('focus', value='true'): errs.append('window never gained focus (clipboard unreadable)')
    if not one('done'): errs.append('fixture did not finish')
    def res(label):
        rows = [d for d in logs if d['name'] == 'clip_result' and d.get('label') == label]
        if len(rows) != 1:
            errs.append(f'{label}: expected exactly one clip_result, got {len(rows)}'); return None
        return rows[0]
    c = res('control_plain')
    if c and not (c['clip'] == 'present' and c['textMatch'] == 'true' and c['sensitive'] == 'false'):
        errs.append('control_plain: plain copy did not read back as plain text without the sensitive extra')
    for label in ('host_direct', 'copySensitive'):
        r = res(label)
        if r and not (r['clip'] == 'present' and r['textMatch'] == 'true' and r['sensitive'] == 'true'
                      and int(r['extraKeys']) >= 1 and r['api'] == api):
            errs.append(f'{label}: exact text with the sensitive extra not read back')
        if r and int(api) >= 33 and r.get('constMatches') != 'true':
            errs.append(f'{label}: ClipDescription.EXTRA_IS_SENSITIVE != the extras key checked')
    if not one('host_reply', value='true'): errs.append('host did not answer true (fell back or absent)')
    if not one('bad_args_reply', code='args'): errs.append('missing text did not return host error "args"')
    u = res('bad_args_untouched')
    if u and not (u['clip'] == 'present' and u['textMatch'] == 'true' and u['sensitive'] == 'false'):
        errs.append('bad_args_untouched: clipboard changed by a rejected call')
    crash = ''
    p = os.path.join(outdir, 'crash.log')
    if os.path.exists(p): crash = open(p, errors='replace').read()
    if re.search(r'FATAL EXCEPTION|Fatal signal', crash): errs.append('fatal crash markers in crash buffer')
    full = ''
    for f in glob.glob(os.path.join(outdir, 'logcat-*.txt')): full += open(f, errors='replace').read()
    if not full: errs.append('no full logcat collected')
    elif re.search(r'ANR in|Force finishing', full): errs.append('ANR/force-finish markers in full logcat')
    for e in errs: print('FAIL:', e)
    if errs: sys.exit(1)
    print('PASS: all steps evidenced')
main()
