#!/usr/bin/env python3
"""Fail-closed verifier for the Android share-sheet qualification evidence.
Usage: verify-log.py fixture.log EXPECT_API evidence_dir
Exit 0 only when every asserted fact is present. Missing evidence is a failure.

SCOPE: the real SharingPage and its real default share function (share_plus) on an emulator, with
synthetic invite data. Asserts: the invite dialog shows the exact synthetic link; Share opens the real
Android chooser (harness-observed resumed activity, never a mock) twice (open, cancel, retry); the chooser
UI dump contains the exact link text; cancelling with BACK returns to the app with no clipboard write, no
"copied" label, no fallback notice, the Share button usable again and the link still shown; the harness
never taps in the chooser. NOT: a recipient app receiving the text, other platforms, a release build,
hardware. Emulator-only evidence says nothing about macOS or Windows share behavior."""
import glob, os, re, sys
LOG = re.compile(r'SHAREFX ev=log name=(\w+)(.*)')
MARK = re.compile(r'HARNESS ev=mark name=(\w+) n=(\d+) value=(\S*)')
def kv(s): return dict(re.findall(r'(\w+)=(\S*)', s))
def main():
    path, api, outdir = sys.argv[1], sys.argv[2], sys.argv[3]
    text = open(path, errors='replace').read()
    errs = []
    if f'API={api}' not in text: errs.append(f'emulator API not {api}')
    logs, marks = [], {}
    for line in text.splitlines():
        m = MARK.search(line)
        if m: marks[(m.group(1), int(m.group(2)))] = m.group(3); continue
        m = LOG.search(line)
        if m:
            d = kv(m.group(2)); d['name'] = m.group(1); logs.append(d)
    names = [d['name'] for d in logs]
    for d in logs:
        if d['name'] == 'error': errs.append('fixture error: ' + d.get('what', '?'))
    if 'fixture_start' not in names: errs.append('fixture never started')
    link = None
    for d in logs:
        if d['name'] == 'fixture_start': link = d.get('expected_link')
    if not link: errs.append('fixture_start missing expected_link')
    dlg = [d for d in logs if d['name'] == 'dialog_open']
    if len(dlg) != 1 or dlg[0].get('link_matches') != 'true':
        errs.append('invite dialog does not show the exact synthetic link')
    for n in (1, 2):
        taps = [d for d in logs if d['name'] == 'share_tap' and d.get('n') == str(n)]
        if len(taps) != 1 or taps[0].get('tapped') != 'true': errs.append(f'share tap {n} missing')
        if marks.get(('chooser_foreground', n)) != 'yes':
            errs.append(f'chooser {n}: real chooser/resolver activity never reached the foreground')
        ui = os.path.join(outdir, f'ui-chooser-{n}.xml')
        if not os.path.exists(ui): errs.append(f'chooser {n}: no uiautomator dump')
        elif link and link not in open(ui, errors='replace').read().replace('&amp;', '&'):
            errs.append(f'chooser {n}: exact link text not found in the chooser UI dump')
        post = os.path.join(outdir, f'ui-after-{n}.xml')
        if not os.path.exists(post): errs.append(f'after {n}: no independent UI dump')
        elif re.search(r'Copied|Sharing could not open|Sharing and copying failed',open(post,errors='replace').read()): errs.append(f'after {n}: false notice in UI dump')
        if marks.get(('back_pressed', n)) != 'yes': errs.append(f'chooser {n}: harness did not close it with BACK')
        if not [d for d in logs if d['name'] == 'resumed' and d.get('n') == str(n)]:
            errs.append(f'app did not resume after chooser {n}')
        a = [d for d in logs if d['name'] == 'after_share' and d.get('n') == str(n)]
        if len(a) != 1: errs.append(f'after_share {n} missing'); continue
        a = a[0]
        if a.get('copies') != '0': errs.append(f'after chooser {n}: clipboard written ({a.get("copies")})')
        if a.get('copied_label') != 'false': errs.append(f'after chooser {n}: Copied label shown')
        if a.get('notice') != 'false': errs.append(f'after chooser {n}: fallback notice shown')
        if a.get('share_enabled') != 'true': errs.append(f'after chooser {n}: Share button not usable again')
        if a.get('dialog_present') != 'true' or a.get('link_still_shown') != 'true':
            errs.append(f'after chooser {n}: invite link no longer shown')
    if 'copy_called' in names: errs.append('copy was called during the run')
    if 'done' not in names: errs.append('fixture did not finish')
    if marks.get(('tap_in_chooser', 0)) != 'none': errs.append('harness did not assert it never tapped')
    # Fatal markers for our package in any collected logcat or the crash buffer.
    for f in glob.glob(os.path.join(outdir, 'logcat-*.txt')) + [os.path.join(outdir, 'crash.log')]:
        if not os.path.exists(f): continue
        for line in open(f, errors='replace'):
            if re.search(r'FATAL EXCEPTION|ANR in app\.otpanda|Process: app\.otpanda.*(died|crash)', line):
                errs.append(f'crash/ANR marker in {os.path.basename(f)}: {line.strip()[:120]}'); break
    if errs:
        print('FAIL'); [print(' -', e) for e in errs]; sys.exit(1)
    print('share qualification evidence OK')
if __name__ == '__main__': main()
