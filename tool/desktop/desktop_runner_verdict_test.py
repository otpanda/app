import copy
import json
import os
import subprocess
import unittest
from unittest.mock import patch

from desktop_runner_verdict import MAC, PLATFORMS, confirmed_never_started_mac, main


RUN = 12345678


def catalogue():
    jobs = [
        dict(name=name, run_id=RUN, run_attempt=1, status='completed',
             labels=[label], conclusion='success', runner_id=3,
             runner_name='Hosted', steps=[{'number': 1}])
        for name, label in PLATFORMS.items()
    ]
    mac = next(row for row in jobs if row['name'] == MAC)
    mac.update(conclusion='cancelled', runner_id=0, runner_name='', steps=[],
               started_at='2026-12-16T19:24:04Z')
    return {'jobs': jobs, 'total_count': len(jobs)}, mac


class DesktopRunnerVerdictTest(unittest.TestCase):
    def test_pre_assignment_cancellation_with_or_without_annotation(self):
        data, mac = catalogue()
        self.assertTrue(confirmed_never_started_mac(data, RUN, 1))
        # started_at can be present on a queued cancellation. Annotation
        # wording/availability deliberately does not affect the decision.
        mac.update(runner_id=None, runner_name=None)
        self.assertTrue(confirmed_never_started_mac(data, RUN, 2))

    def test_non_capacity_and_ambiguous_results_stay_blocking(self):
        cases = [dict(conclusion='failure'), dict(conclusion='skipped'),
                 dict(status='queued'), dict(runner_id=731),
                 dict(runner_name='Hosted'), dict(steps=[{'number': 1}]),
                 dict(steps=None), dict(runner_id=False), dict(labels=[]),
                 dict(run_id=RUN + 1), dict(run_attempt=2)]
        for change in cases:
            with self.subTest(change=change):
                data, mac = catalogue()
                mac.update(change)
                self.assertFalse(confirmed_never_started_mac(data, RUN, 1))
        for key in ('runner_id', 'runner_name', 'steps'):
            with self.subTest(missing=key):
                data, mac = catalogue()
                del mac[key]
                self.assertFalse(confirmed_never_started_mac(data, RUN, 1))

    def test_missing_duplicate_partial_and_non_mac_failure_stay_blocking(self):
        for conclusion in ('failure', 'cancelled', 'skipped'):
            data, mac = catalogue()
            next(row for row in data['jobs'] if row is not mac)['conclusion'] = conclusion
            self.assertFalse(confirmed_never_started_mac(data, RUN, 1))
        data, mac = catalogue()
        data['jobs'].append(copy.copy(mac))
        self.assertFalse(confirmed_never_started_mac(data, RUN, 1))
        data['total_count'] += 1
        self.assertFalse(confirmed_never_started_mac(data, RUN, 1))
        data, mac = catalogue()
        data['jobs'].remove(mac)
        data['total_count'] -= 1
        self.assertFalse(confirmed_never_started_mac(data, RUN, 1))

    def test_cli_uses_exact_attempt_and_fails_on_read_error(self):
        data, _ = catalogue()
        env = {'GITHUB_REPOSITORY': 'otpanda/app', 'GITHUB_RUN_ID': str(RUN),
               'GITHUB_RUN_ATTEMPT': '2', 'DESKTOP_MATRIX_RESULT': 'failure'}
        with patch.dict(os.environ, env, clear=True), patch(
                'desktop_runner_verdict.subprocess.run') as run:
            run.return_value.stdout = json.dumps(data)
            with patch('builtins.print') as output:
                for result in ('failure', 'cancelled', 'abandoned'):
                    with self.subTest(result=result), patch.dict(
                            os.environ, {'DESKTOP_MATRIX_RESULT': result}):
                        self.assertEqual(main(), 0)
                        self.assertTrue(output.call_args.args[0].startswith('::warning::'))
                        self.assertIn(f'/runs/{RUN}/attempts/2/jobs?', run.call_args.args[0][-1])
                run.side_effect = subprocess.CalledProcessError(1, 'gh')
                self.assertEqual(main(), 1)
                self.assertTrue(output.call_args.args[0].startswith('::error::'))

    def test_success_short_circuits_and_skipped_does_not_pass(self):
        with patch.dict(os.environ, {'DESKTOP_MATRIX_RESULT': 'success'}), patch(
                'desktop_runner_verdict.subprocess.run') as run, patch('builtins.print'):
            self.assertEqual(main(), 0)
            run.assert_not_called()
        for result in ('skipped', 'unknown'):
            with patch.dict(os.environ, {'DESKTOP_MATRIX_RESULT': result}), patch('builtins.print'):
                self.assertEqual(main(), 1)


if __name__ == '__main__':
    unittest.main()
