#!/usr/bin/env python3
"""Test prior APK selection and retry behavior with no network."""
import copy
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import json
import os
import signal
import subprocess
import textwrap
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('fixtures', Path(__file__).with_name('release-android-fixtures.py'))
f = importlib.util.module_from_spec(spec)
spec.loader.exec_module(f)


def hashed(data):
    return hashlib.sha256(data).hexdigest()


def release(number, published_at, pair=False):
    tag = f'v1.0.0a1.{number}'
    assets = []
    downloads = {}
    if pair:
        for name in f.release_names(tag):
            apk = name.encode()
            for suffix, blob in (('', apk), ('.sha256', f'{hashed(apk)}  {name}\n'.encode())):
                uri = f'{f.RELEASE}/{tag}/{name}{suffix}'
                assets.append({'id': 100 + len(assets), 'name': name + suffix, 'browser_download_url': uri,
                               'digest': 'sha256:' + hashed(blob), 'state': 'uploaded'})
                downloads[uri] = blob
    return {'tag_name': tag, 'draft': False, 'published_at': published_at, 'id': number, 'assets': assets}, downloads


class FixtureTests(unittest.TestCase):
    def test_catalogue_auth_drops_on_all_redirects_and_is_never_sent_to_assets(self):
        catalogue = f'{f.API}/releases?per_page=100&page=1'
        blob = 'https://release-assets.githubusercontent.com/redirected-asset'
        with patch.dict(os.environ, {'OTPANDA_RELEASE_CATALOGUE_TOKEN': 'fixture-read-token'}):
            request = f.fixture_request(catalogue, catalogue=True)
            self.assertEqual(request.get_header('Authorization'), 'Bearer fixture-read-token')
            redirect = urllib.request.HTTPRedirectHandler()
            for status in (301, 302, 303, 307, 308):
                for target in (blob, catalogue):
                    with self.subTest(status=status, target=target):
                        try:
                            forwarded = redirect.redirect_request(request, None, status, '', {}, target)
                        except urllib.error.HTTPError as error:
                            # Older Python rejects 308 instead of forwarding it.
                            self.assertEqual(error.code, 308)
                            self.assertEqual(status, 308)
                        else:
                            self.assertFalse(forwarded.has_header('Authorization'))
            for target in (blob, f'{f.RELEASE}/v1.0.0a1.16/app.apk',
                           f'{f.RELEASE}/v1.0.0a1.16/app.apk.sha256',
                           f'{f.API}/releases/tags/v1.0.0a1.16',
                           f'{f.API}/actions/runs/1',
                           'https://api.github.com@release-assets.githubusercontent.com/repos/otpanda/app/releases'):
                with self.subTest(target=target):
                    self.assertFalse(f.fixture_request(target).has_header('Authorization'))
                    with self.assertRaisesRegex(ValueError, 'non-catalogue'):
                        f.fixture_request(target, catalogue=True)
            with patch.object(f, 'read_url', return_value=(b'[]', '')) as read:
                self.assertEqual(f.catalogue(), [])
                self.assertTrue(read.call_args.kwargs['catalogue'])

    def test_publisher_requires_the_successful_attempt_proof_id(self):
        workflow = Path(__file__).resolve().parents[1] / '.github/workflows/release.yml'
        source = workflow.read_text()
        producer = source.split('  android-installed:\n', 1)[1].split('  android-publish:\n', 1)[0]
        publisher = source.split('  android-publish:\n', 1)[1].split('  deploy-web:\n', 1)[0]
        self.assertIn('proof-artifact-id: ${{ steps.upload-installed-proof.outputs.artifact-id }}', producer)
        self.assertRegex(producer, r'id: upload-installed-proof\n        if: \$\{\{ success\(\) \}\}')
        self.assertIn('name: actual-release-android-installed-proof-${{ github.run_attempt }}', producer)
        self.assertIn('name: android-installed-diagnostics-${{ github.run_attempt }}', producer)
        self.assertIn('needs: [android, android-installed]', publisher)
        self.assertIn('PROOF_ARTIFACT_ID: ${{ needs.android-installed.outputs.proof-artifact-id }}', publisher)
        self.assertIn('artifact-ids: ${{ needs.android-installed.outputs.proof-artifact-id }}', publisher)
        self.assertIn('path: installed-proof\n          merge-multiple: true', publisher)
        self.assertNotIn('name: actual-release-android-installed-proof', publisher)
        self.assertLess(publisher.index('Require the successful install proof artifact ID'),
                        publisher.index('artifact-ids:'))
        self.assertLess(publisher.index('artifact-ids:'),
                        publisher.index('release-android-publish-proof.sh'))
        guard_step = publisher.split('      - name: Require the successful install proof artifact ID\n', 1)[1]
        guard = textwrap.dedent(guard_step.split('        run: |\n', 1)[1].split('      - ', 1)[0])
        for proof_id, accepted in (('', False), ('0', False), ('1,2', False),
                                   ('17044919419', True)):
            with self.subTest(proof_id=proof_id):
                result = subprocess.run(['bash', '-e', '-c', guard],
                                        env=os.environ | {'PROOF_ARTIFACT_ID': proof_id},
                                        capture_output=True, check=False)
                self.assertEqual(result.returncode == 0, accepted)

    def test_skip_retired_desktop_only_release_sorted_by_publish_time(self):
        a15, _ = release(15, '2026-12-15T00:01Z')
        a14, _ = release(14, '2026-12-14T00:01Z')
        a13, _ = release(13, '2026-12-13T00:01Z', True)
        foo, _ = release(99, '2026-12-18T00:01Z')
        foo['tag_name'] = 'qualification-fixtures'
        self.assertEqual(f.select_previous([a13, a15, a14, foo], a15['tag_name'], 15)['id'], 13)

    def test_late_published_old_draft_from_second_page_is_predecessor(self):
        newest, _ = release(15, '2026-12-15T00:01Z')
        older, _ = release(14, '2026-12-13T00:01Z', True)
        late_draft, _ = release(11, '2026-12-14T00:01Z', True)
        page2 = '<https://api.github.com/repositories/1468668408/releases?per_page=2&page=2>; rel="next"'
        replies = [(json.dumps([newest, older]).encode(), page2), (json.dumps([late_draft]).encode(), '')]
        with patch.object(f, 'read_url', side_effect=replies):
            all_releases = f.catalogue(page_size=2, page_limit=3)
        self.assertEqual(f.select_previous(all_releases, newest['tag_name'], 15)['id'], 11)

    def test_truncated_or_unstable_catalogue_refuses_to_select(self):
        newest, _ = release(15, '2026-12-15T00:01Z')
        oldest, _ = release(13, '2026-12-13T00:01Z', True)
        full = json.dumps([newest, oldest]).encode()
        link = '<https://api.github.com/repos/otpanda/app/releases?per_page=2&page=2>; rel="next"'
        with patch.object(f, 'read_url', return_value=(full, link)), self.assertRaisesRegex(ValueError, 'no predecessor selected'):
            f.catalogue(page_size=2, page_limit=1)
        with patch.object(f, 'read_url', return_value=(full, '')), self.assertRaisesRegex(ValueError, 'no predecessor selected'):
            f.catalogue(page_size=2, page_limit=1)
        with patch.object(f, 'read_url', side_effect=[(full, link), (json.dumps([oldest]).encode(), '')]), self.assertRaisesRegex(ValueError, 'unstable duplicate'):
            f.catalogue(page_size=2, page_limit=2)
        with patch.object(f, 'read_url', side_effect=[(full, link), (b'[]', '')]):
            self.assertEqual(len(f.catalogue(page_size=2, page_limit=2)), 2)

    def test_stable_catalogue_rejects_publication_and_apk_churn(self):
        current, _ = release(15, '2026-12-15T00:01Z')
        prior, _ = release(13, '2026-12-13T00:01Z', True)
        initial = [current, prior]
        changed = copy.deepcopy(initial)
        changed[1]['published_at'] = '2026-12-14T00:02Z'
        asset_change = copy.deepcopy(initial)
        asset_change[1]['assets'][0]['digest'] = 'sha256:' + 'f' * 64
        for changed_rows in (changed, asset_change, initial[:1]):
            with patch.object(f, 'catalogue', side_effect=[initial, changed_rows]), self.assertRaisesRegex(ValueError, 'changed between complete reads'):
                f.stable_catalogue()
        with patch.object(f, 'catalogue', side_effect=[initial, list(reversed(initial))]):
            self.assertEqual(f.stable_catalogue(), initial)

    @unittest.skipUnless(hasattr(signal, 'setitimer'), 'Linux release timer')
    def test_wall_deadline_interrupts_real_slow_drip(self):
        class Drip(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_GET(self):
                self.send_response(200)
                self.send_header('Content-Length', '100')
                self.end_headers()
                try:
                    for _ in range(100):
                        self.wfile.write(b'x')
                        self.wfile.flush()
                        time.sleep(0.025)
                except (BrokenPipeError, ConnectionResetError):
                    pass

        server = ThreadingHTTPServer(('127.0.0.1', 0), Drip)
        serving = threading.Thread(target=lambda: server.serve_forever(poll_interval=0.02), daemon=True)
        serving.start()
        previous = signal.getsignal(signal.SIGALRM)
        try:
            started = time.monotonic()
            with patch.object(f, 'READ_WALL_SECONDS', 0.20), self.assertRaisesRegex(TimeoutError, 'wall deadline'):
                f.read_url(f'http://127.0.0.1:{server.server_port}/slow', 100)
            elapsed = time.monotonic() - started
            self.assertGreaterEqual(elapsed, 0.15)
            self.assertLess(elapsed, 1.5)  # No wall timer would take 2.5 seconds.
            self.assertEqual(signal.getitimer(signal.ITIMER_REAL)[0], 0)
            self.assertEqual(signal.getsignal(signal.SIGALRM), previous)
        finally:
            server.shutdown()
            server.server_close()
            serving.join(timeout=0.5)

    def test_partial_pair_or_wrong_current_fails_closed(self):
        a15, _ = release(15, '2026-12-15T00:01Z')
        a14, _ = release(14, '2026-12-14T00:01Z', True)
        a14['assets'].pop()
        a13, _ = release(13, '2026-12-13T00:01Z', True)
        for releases, tag, identity in (([a15, a14, a13], a15['tag_name'], 15), ([a15, a13], a13['tag_name'], 13), ([a15], a15['tag_name'], 15)):
            with self.assertRaises(ValueError):
                f.select_previous(releases, tag, identity)

    def test_missing_earlier_apks_need_terminal_publisher(self):
        a14, _ = release(14, '2026-12-14T00:01Z')
        for run_state, publish_state, allowed in [('completed', 'skipped', True), ('queued', None, False), ('completed', 'success', False)]:
            data = [dict(workflow_runs=[dict(id=42, head_branch=a14['tag_name'], event='release', status=run_state)]),
                    dict(jobs=[dict(name='android-publish', status='completed', conclusion=publish_state)]), a14]
            with patch.object(f, 'metadata', side_effect=data):
                if allowed:
                    f.confirm_previous_without_apks(a14)
                else:
                    with self.assertRaises(ValueError):
                        f.confirm_previous_without_apks(a14)

    def test_digests_must_match_and_integrity_refusal_is_not_retried(self):
        item, downloads = release(13, '2026-12-13T00:01Z', True)
        calls = []
        def fake(url, path, limit):
            calls.append(url)
            path.write_bytes(downloads[url])
        with tempfile.TemporaryDirectory() as temp, patch.object(f, 'download', fake):
            result = f.previous(item, Path(temp))
            self.assertEqual([x['asset_id'] for x in result['assets']], [100, 102])
            self.assertEqual(len(calls), 4)
            calls.clear()
            downloads[item['assets'][0]['browser_download_url']] = b'tampered'
            with self.assertRaisesRegex(ValueError, 'APK digest mismatch'):
                f.previous(item, Path(temp))
            self.assertEqual(len(calls), 2)

    def test_two_retries_then_limit_and_nontransient_is_one_attempt(self):
        def exercise(errors, expected_delays, should_pass=False):
            values = iter(errors)
            delays, calls = [], []
            def op():
                calls.append(True)
                val = next(values)
                if val is not None:
                    raise val
                return b'ok'
            if should_pass:
                self.assertEqual(f.retry_read('test', op, delays.append), b'ok')
            else:
                with self.assertRaises(OSError):
                    f.retry_read('test', op, delays.append)
            self.assertEqual(len(calls), len(expected_delays) + 1)
            self.assertEqual(delays, expected_delays)
        def http(code, headers=None):
            return urllib.error.HTTPError('https://example.invalid', code, 'test', headers, None)
        exercise([http(503), TimeoutError(), None], [2, 4], True)
        exercise([http(502), http(504), http(503), None], [2, 4])
        exercise([http(404), None], [])
        exercise([http(429, {'Retry-After':'60'}), None], [])
        exercise([http(429, {'Retry-After':'6'}), None], [6], True)
        exercise([OSError('missing disk space')], [])


if __name__ == '__main__':
    unittest.main()
