import copy
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import call, patch

from desktop_runner_verdict import (
    MAC, PLATFORMS, has_hosted_acquisition_failure, main, unassigned_mac_job,
)


REPO = 'otpanda/app'
RUN = 12345678
MAC_ID = 1234503
FAILURE = {
    'annotation_level': 'failure',
    'message': 'The job was not acquired by Runner of type hosted even after multiple attempts',
}
CAPACITY_NOTICE = {
    'annotation_level': 'notice',
    'message': 'Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times.',
}


def catalogue(attempt=1):
    jobs = [
        dict(id=1234501 + i, name=name, run_id=RUN, run_attempt=1,
             status='completed', labels=[label], conclusion='success',
             runner_id=3, runner_name='Hosted', steps=[{'number': 1}])
        for i, (name, label) in enumerate(PLATFORMS.items())
    ]
    mac = next(row for row in jobs if row['name'] == MAC)
    mac.update(conclusion='cancelled', runner_id=0, runner_name='', steps=[],
               run_attempt=attempt, started_at='2026-12-16T19:24:04Z',
               check_run_url=f'https://api.github.com/repos/{REPO}/check-runs/{MAC_ID}')
    return {'jobs': jobs, 'total_count': len(jobs)}, mac


def env(summary_path, attempt=1):
    return {'GITHUB_REPOSITORY': REPO, 'GITHUB_RUN_ID': str(RUN),
            'GITHUB_RUN_ATTEMPT': str(attempt), 'DESKTOP_MATRIX_RESULT': 'failure',
            'GITHUB_STEP_SUMMARY': str(summary_path)}


class DesktopRunnerVerdictTest(unittest.TestCase):
    def test_exact_pre_assignment_cancellation_is_a_candidate_not_evidence_of_capacity(self):
        data, mac = catalogue(attempt=2)
        self.assertEqual(unassigned_mac_job(data, REPO, RUN, 2), MAC_ID)
        # started_at can be present despite zero steps. Linux and Windows may
        # be carried from a previous attempt when retrying just the Mac job.
        mac.update(runner_id=None, runner_name=None)
        self.assertEqual(unassigned_mac_job(data, REPO, RUN, 2), MAC_ID)
        self.assertIsNone(unassigned_mac_job(data, REPO, RUN, 3))

    def test_non_capacity_and_ambiguous_mac_results_stay_blocking(self):
        cases = [dict(conclusion='failure'), dict(conclusion='skipped'),
                 dict(status='queued'), dict(runner_id=731),
                 dict(runner_name='Hosted'), dict(steps=[{'number': 1}]),
                 dict(steps=None), dict(runner_id=False), dict(labels=[]),
                 dict(run_id=RUN + 1), dict(run_attempt=2), dict(id=True),
                 dict(id=0)]
        for change in cases:
            with self.subTest(change=change):
                data, mac = catalogue()
                mac.update(change)
                self.assertIsNone(unassigned_mac_job(data, REPO, RUN, 1))
        for key in ('id', 'runner_id', 'runner_name', 'steps'):
            with self.subTest(missing=key):
                data, mac = catalogue()
                del mac[key]
                self.assertIsNone(unassigned_mac_job(data, REPO, RUN, 1))

    def test_missing_or_contradictory_checks_api_link_blocks(self):
        for link in ('https://api.github.com/repos/other/app/check-runs/1234503',
                     'https://api.github.com/repos/otpanda/app/check-runs/1234504',
                     'https://api.github.com/repos/otpanda/app/check-runs/1234503?x=1',
                     'https://api.github.com.invalid.test/repos/otpanda/app/check-runs/1234503',
                     None):
            with self.subTest(link=link):
                data, mac = catalogue()
                mac['check_run_url'] = link
                self.assertIsNone(unassigned_mac_job(data, REPO, RUN, 1))
        data, mac = catalogue()
        del mac['check_run_url']
        self.assertIsNone(unassigned_mac_job(data, REPO, RUN, 1))

    def test_missing_duplicate_partial_and_non_mac_failure_stay_blocking(self):
        for conclusion in ('failure', 'cancelled', 'skipped'):
            data, mac = catalogue()
            next(row for row in data['jobs'] if row is not mac)['conclusion'] = conclusion
            self.assertIsNone(unassigned_mac_job(data, REPO, RUN, 1))
        data, mac = catalogue()
        data['jobs'].append(copy.copy(mac))
        self.assertIsNone(unassigned_mac_job(data, REPO, RUN, 1))
        data['total_count'] += 1
        self.assertIsNone(unassigned_mac_job(data, REPO, RUN, 1))
        data, mac = catalogue()
        data['jobs'].remove(mac)
        data['total_count'] -= 1
        self.assertIsNone(unassigned_mac_job(data, REPO, RUN, 1))

    def test_only_explicit_hosted_acquisition_failure_is_positive_evidence(self):
        self.assertTrue(has_hosted_acquisition_failure([FAILURE]))
        self.assertTrue(has_hosted_acquisition_failure([FAILURE, CAPACITY_NOTICE]))
        for annotations in ([], {}, [None], [CAPACITY_NOTICE], [FAILURE] * 100,
                            [{'annotation_level': 'failure', 'message': 'Canceled by user'}],
                            [FAILURE, {'annotation_level': 'failure', 'message': 'compile failed'}]):
            with self.subTest(annotations=annotations[:2] if isinstance(annotations, list) else annotations):
                self.assertFalse(has_hosted_acquisition_failure(annotations))

    def test_one_matching_annotation_cannot_hide_competing_or_malformed_evidence(self):
        for row in ({}, {'annotation_level': 'notice'},
                    {'annotation_level': 'warning', 'message': 5},
                    {'message': CAPACITY_NOTICE['message']},
                    {'annotation_level': 'warning', 'message': 'Canceled by user'},
                    {'annotation_level': 'notice', 'message': 'Canceled by user'},
                    {'annotation_level': 'notice', 'message': 'Runner lost while executing'},
                    {'annotation_level': 'failure', 'message': ''}):
            with self.subTest(row=row):
                self.assertFalse(has_hosted_acquisition_failure([FAILURE, CAPACITY_NOTICE, row]))

    def test_confirmed_capacity_cancellation_keeps_gate_green_but_coverage_unverified(self):
        data, _ = catalogue(attempt=2)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'summary.md'
            with patch.dict(os.environ, env(path, attempt=2), clear=True), patch(
                    'desktop_runner_verdict.api', side_effect=[data, [FAILURE, CAPACITY_NOTICE]]) as get, patch('builtins.print') as output:
                self.assertEqual(main(), 0)
                self.assertTrue(output.call_args.args[0].startswith('::warning::macOS did not run'))
                self.assertEqual(get.call_args_list, [
                    call(f'repos/otpanda/app/actions/runs/{RUN}/attempts/2/jobs?per_page=100'),
                    call(f'repos/otpanda/app/check-runs/{MAC_ID}/annotations?per_page=100'),
                ])
            summary = path.read_text()
            self.assertIn('macOS did not run; coverage unverified.', summary)
            self.assertIn(f'/actions/runs/{RUN}/job/{MAC_ID}', summary)
            self.assertIn('no extra retry was scheduled', summary)
            self.assertNotIn('macOS passed', summary)

    def test_summary_notice_alone_and_api_errors_block(self):
        data, _ = catalogue()
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'summary.md'
            for annotations in ([CAPACITY_NOTICE], subprocess.CalledProcessError(1, 'gh')):
                with self.subTest(annotations=annotations), patch.dict(os.environ, env(path), clear=True), patch(
                        'desktop_runner_verdict.api', side_effect=[data, annotations]), patch('builtins.print') as output:
                    self.assertEqual(main(), 1)
                    self.assertTrue(output.call_args.args[0].startswith('::error::'))
                    self.assertFalse(path.exists())

    def test_actual_mac_failure_never_checks_for_capacity(self):
        data, mac = catalogue()
        mac.update(conclusion='failure', runner_id=9, runner_name='Hosted', steps=[{'number': 1}])
        with tempfile.TemporaryDirectory() as directory, patch.dict(
                os.environ, env(Path(directory) / 'summary.md'), clear=True), patch(
                'desktop_runner_verdict.api', return_value=data) as get, patch('builtins.print'):
            self.assertEqual(main(), 1)
            get.assert_called_once()

    def test_success_reports_coverage_and_does_not_need_runner_api(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'summary.md'
            with patch.dict(os.environ, env(path) | {'DESKTOP_MATRIX_RESULT': 'success'}, clear=True), patch(
                    'desktop_runner_verdict.api') as get, patch('builtins.print'):
                self.assertEqual(main(), 0)
                get.assert_not_called()
            self.assertEqual(path.read_text(), 'Desktop coverage: macOS, Windows and Linux passed.\n')
        for result in ('skipped', 'unknown'):
            with patch.dict(os.environ, {'DESKTOP_MATRIX_RESULT': result}, clear=True), patch('builtins.print'):
                self.assertEqual(main(), 1)


if __name__ == '__main__':
    unittest.main()
