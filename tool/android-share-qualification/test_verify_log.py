#!/usr/bin/env python3
"""Self-test for verify-log.py: a complete synthetic evidence set passes and each single removal or
corruption fails. Runs without an emulator (python3 tool/android-share-qualification/test_verify_log.py)."""
import os, subprocess, sys, tempfile
here = os.path.dirname(os.path.abspath(__file__))
LINK = 'https://otpanda.github.io/app/#/invite/SHAREFXTOKEN0001'
def good_lines():
    L = ['API=34', f'SHAREFX ev=log name=fixture_start expected_link={LINK}',
         f'SHAREFX ev=log name=dialog_open link_matches=true link={LINK}']
    for n in (1, 2):
        L += [f'SHAREFX ev=log name=share_tap n={n} tapped=true',
              f'HARNESS ev=mark name=chooser_foreground n={n} value=yes',
              f'HARNESS ev=mark name=back_pressed n={n} value=yes',
              f'SHAREFX ev=log name=resumed n={n}',
              f'SHAREFX ev=log name=after_share n={n} copies=0 copied_label=false notice=false share_enabled=true dialog_present=true link_still_shown=true']
    L += ['SHAREFX ev=log name=done copies=0', 'HARNESS ev=mark name=tap_in_chooser n=0 value=none']
    return L
def run(lines, ui=True, crash=''):
    with tempfile.TemporaryDirectory() as d:
        open(os.path.join(d, 'fixture.log'), 'w').write('\n'.join(lines) + '\n')
        if ui:
            for n in (1, 2):
                open(os.path.join(d, f'ui-chooser-{n}.xml'), 'w').write(f'<node text="{LINK}"/>')
                open(os.path.join(d, f'ui-after-{n}.xml'), 'w').write('<node text="Share"/>')
        if crash: open(os.path.join(d, 'logcat-run.txt'), 'w').write(crash)
        return subprocess.run([sys.executable, os.path.join(here, 'verify-log.py'),
                               os.path.join(d, 'fixture.log'), '34', d], capture_output=True, text=True).returncode
ok = run(good_lines()) == 0
bad = {
 'missing link': lambda: run([l.replace('expected_link=', 'other=') for l in good_lines()]),
 'no ui dump': lambda: run(good_lines(), ui=False),
 'wrong api': lambda: run(['API=33'] + good_lines()[1:]),
 'clipboard written': lambda: run([l.replace('copies=0 copied_label', 'copies=1 copied_label') for l in good_lines()]),
 'notice shown': lambda: run([l.replace('notice=false', 'notice=true') for l in good_lines()]),
 'share disabled': lambda: run([l.replace('share_enabled=true', 'share_enabled=false') for l in good_lines()]),
 'copy called': lambda: run(good_lines() + ['SHAREFX ev=log name=copy_called n=1']),
 'no retry chooser': lambda: run([l for l in good_lines() if 'chooser_foreground n=2' not in l]),
 'no back': lambda: run([l for l in good_lines() if 'back_pressed n=1' not in l]),
 'link mismatch': lambda: run([l.replace('link_matches=true', 'link_matches=false') for l in good_lines()]),
 'no tap assert': lambda: run([l for l in good_lines() if 'tap_in_chooser' not in l]),
 'fixture error': lambda: run(good_lines() + ['SHAREFX ev=log name=error what=x']),
 'crash marker': lambda: run(good_lines(), crash='E AndroidRuntime: FATAL EXCEPTION: main'),
}
fails = [k for k, f in bad.items() if f() == 0]
# chooser dump without the link
with tempfile.TemporaryDirectory() as d:
    open(os.path.join(d, 'fixture.log'), 'w').write('\n'.join(good_lines()) + '\n')
    for n in (1, 2): open(os.path.join(d, f'ui-chooser-{n}.xml'), 'w').write('<node text="something else"/>')
    if subprocess.run([sys.executable, os.path.join(here, 'verify-log.py'), os.path.join(d, 'fixture.log'), '34', d],
                      capture_output=True).returncode == 0: fails.append('link absent in chooser dump')
if not ok: print('good evidence rejected'); sys.exit(1)
if fails: print('verifier accepted bad evidence:', fails); sys.exit(1)
print('verify-log self-test OK (1 pass case,', len(bad), 'fail cases)')
