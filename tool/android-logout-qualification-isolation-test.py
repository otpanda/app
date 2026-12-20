#!/usr/bin/env python3
"""Command-order test only; no real adb, emulator, server or network."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().with_name('android-logout-qualification.sh')
ADB = r'''#!/usr/bin/env python3
import json, os, sys
cmd = sys.argv[3:]
with open(os.environ['TRACE'], 'a') as f: f.write(json.dumps(['adb', *cmd]) + '\n')
mode = os.environ['TEST_CASE']
if cmd == ['shell', 'getprop', 'ro.kernel.qemu']: print('0' if mode == 'handset' else '1')
elif cmd == ['shell', 'id', '-u']: print('2000' if mode == 'no_root' else '0')
elif cmd == ['shell', 'pm', 'path', 'app.otpanda']: print('package:/disposable/base.apk')
elif cmd[:4] == ['shell', 'run-as', 'app.otpanda', 'sha256sum']:
    trace = open(os.environ['TRACE']).read()
    checks = trace.count('sha256sum')
    phase_changed = 'OTPANDA_LOGOUT_PHASE=recover' in trace
    destroyed_on_restart = mode == 'lost_after_restart' and 'OTPANDA_LOGOUT_PHASE=restart' in trace
    print(('c' if destroyed_on_restart else 'b' if phase_changed or mode == 'changed_storage' and checks > 1 else 'a') * 64 + '  pending')
elif len(cmd) > 2 and cmd[0] == 'shell' and cmd[1] in ('iptables','ip6tables'):
    v6 = cmd[1] == 'ip6tables'
    if cmd[2] == '-C' and v6 and mode == 'missing_ipv6': sys.exit(1)
    if cmd[2] == '-S':
        print('-P OUTPUT ACCEPT')
        if v6 and mode == 'rule_preceded': print('-A OUTPUT -j ACCEPT')
        reject = 'icmp6-port-unreachable' if v6 else 'icmp-port-unreachable'
        print(f'-A OUTPUT ! -o lo -j REJECT --reject-with {reject}')
        print('-A OUTPUT -j ACCEPT')
'''
NODE = '''#!/bin/sh
printf '%s\\n' '["node"]' >> "$TRACE"
echo READY
exec sleep 20
'''
FLUTTER = '''#!/usr/bin/env python3
import json, os, sys
with open(os.environ['TRACE'], 'a') as f: f.write(json.dumps(['flutter', *sys.argv[1:]]) + '\\n')
assert '--dart-define=OTPANDA_LOGOUT_NETWORK_ISOLATED=true' in sys.argv
assert '--no-uninstall' in sys.argv
phase = next(x.rsplit('=',1)[1] for x in sys.argv if 'OTPANDA_LOGOUT_PHASE=' in x)
with open('out/harness.log', 'a') as f:
    f.write(f'LOGOUT_FIXTURE launch isolation verified: {phase}\\nLOGOUT_FIXTURE finish isolation verified: {phase}\\n')
if os.environ['TEST_CASE'] == 'flutter_failure':
    print('SHOTPART:fixture-failure:0:1:AA==')
    sys.exit(1)
if phase == 'restart' and os.environ['TEST_CASE'] != 'missing_grant_boundary':
    print('LOGOUT_QUALIFICATION fresh grant confirmed, successor admission deliberately held')
print('LOGOUT_QUALIFICATION ' + phase + ' complete')
'''


class HarnessIsolationTest(unittest.TestCase):
    def check_fixture(self, mode, matrix='ordinary'):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp)
            for name, source in [('adb', ADB), ('node', NODE), ('flutter', FLUTTER), ('npm', '#!/bin/sh\nexit 0\n')]:
                f = p / name
                f.write_text(source)
                f.chmod(0o700)
            trace = p / 'trace'
            trace.touch()
            env = os.environ | {'TRACE': str(trace), 'TEST_CASE': mode, 'MODE': matrix, 'DEVICE': 'emulator-5554',
                                'PATH': str(p) + ':' + os.environ['PATH'], 'API_DIR': tmp}
            result = subprocess.run(['bash', str(SCRIPT), str(p / 'out')], env=env, cwd=tmp, capture_output=True, text=True, timeout=16)
            observed = [json.loads(row) for row in trace.read_text().splitlines()]
            files = {str(f.relative_to(p / 'out')) for f in (p / 'out').rglob('*') if f.is_file()}
            return result, observed, files

    def test_blocks_before_process_launch(self):
        for mode in ('handset', 'no_root', 'missing_ipv6', 'rule_preceded'):
            with self.subTest(mode=mode):
                result, observed, files = self.check_fixture(mode)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(any(c[0] in ('flutter', 'node') for c in observed))

    def test_rechecks_guest_and_captures_evidence_after_failure(self):
        result, observed, files = self.check_fixture('flutter_failure')
        self.assertNotEqual(result.returncode, 0)
        last_flutter = next(i for i, c in enumerate(observed) if c[0] == 'flutter')
        self.assertIn(['adb', 'shell', 'ip6tables', '-C', 'OUTPUT', '!', '-o', 'lo', '-j', 'REJECT'], observed[last_flutter + 1:])
        self.assertIn('shots/fixture-failure.png', files)
        self.assertEqual(sum(1 for c in observed if c[0] == 'flutter'), 1)

    def test_enforces_both_families_before_loopback_launch_and_rechecks(self):
        result, observed, files = self.check_fixture('ordinary')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        v4 = ['adb', 'shell', 'iptables', '-C', 'OUTPUT', '!', '-o', 'lo', '-j', 'REJECT']
        v6 = ['adb', 'shell', 'ip6tables', '-C', 'OUTPUT', '!', '-o', 'lo', '-j', 'REJECT']
        for check in (v4, v6):
            self.assertLess(observed.index(check), observed.index(['node']))
            self.assertEqual(observed.count(check), 5)
        self.assertEqual(sum(1 for c in observed if c[0] == 'flutter'), 2)
        self.assertIn(['adb', 'shell', 'am', 'force-stop', 'app.otpanda'], observed)

    def test_interruption_keeps_package_and_exact_sealed_bytes(self):
        result, observed, files = self.check_fixture('ordinary', matrix='interrupted')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('storage-continuity.txt', files)
        self.assertEqual(sum(1 for c in observed if c[:5] == ['adb','shell','run-as','app.otpanda','sha256sum']), 7)
        self.assertIn('terminal-continuity.txt', files)
        self.assertIn('resume-boundary.txt', files)
        self.assertEqual(sum(1 for c in observed if c[0] == 'flutter'), 4)
        self.assertEqual(observed.count(['adb', 'shell', 'am', 'force-stop', 'app.otpanda']), 3)

    def test_interruption_requires_enrollment_stage_boundary_before_resume(self):
        result, observed, files = self.check_fixture('missing_grant_boundary', matrix='interrupted')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('resume-boundary.txt', files)
        self.assertEqual(sum(1 for c in observed if c[0] == 'flutter'), 3)

    def test_interruption_blocks_recovery_when_sealed_bytes_change(self):
        result, observed, files = self.check_fixture('changed_storage', matrix='interrupted')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('storage-continuity.txt', files)
        self.assertEqual(sum(1 for c in observed if c[0] == 'flutter'), 1)

    def test_rejects_terminal_file_loss_during_relaunch(self):
        result, observed, files = self.check_fixture('lost_after_restart')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('terminal-continuity.txt', files)
        self.assertEqual(sum(1 for c in observed if c[0] == 'flutter'), 2)


if __name__ == '__main__':
    unittest.main()
