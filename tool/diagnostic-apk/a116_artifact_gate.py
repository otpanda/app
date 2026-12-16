#!/usr/bin/env python3
"""Test-identity-only GitHub Actions handoff. No production signing or retained collector output."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import stat
import runpy
import subprocess
import tempfile
import urllib.error
import urllib.request
import zipfile

REPO = 'otpanda/app'
API = f'https://api.github.com/repos/{REPO}/actions'
MAX_APK = 95_000_000
MAX_ZIP = 96_000_000
MATRIX = tuple((m, f) for m in ('status', 'clean') for f in ('google', 'fdroid'))
SOURCES = {'status': ('e5e29829385e0c5e68c8e994cc40ca7bd165fe2a', '9.0.0-fixture-status', 99001),
           'clean': ('1d7fd37c2ad6c737d40034c9e2f20ff8f2526c95', '9.0.0-fixture-clean', 99002)}
NUM = re.compile(r'[1-9][0-9]{0,19}')
SHA = re.compile(r'[a-f0-9]{40}')
DIG = re.compile(r'[a-f0-9]{64}')


def need(ok, why):
    if not ok:
        raise ValueError(why)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def canonical(doc):
    return json.dumps(doc, sort_keys=True, separators=(',', ':')).encode('ascii')


def identity(run_id, attempt, commit, mode, flavor):
    need(NUM.fullmatch(run_id) and attempt == '1' and SHA.fullmatch(commit), 'not the intended run/attempt/SHA')
    need((mode, flavor) in MATRIX, 'not a fixture case')
    source, version, code = SOURCES[mode]
    return {'repository': REPO, 'run_id': run_id, 'attempt': attempt, 'workflow_sha': commit,
            'mode': mode, 'flavor': flavor, 'source': source, 'version': version, 'code': code}


def artifact_name(expected):
    return 'otp579-test-unsigned-{run_id}-{attempt}-{mode}-{flavor}'.format(**expected)


def stage(apk, out, expected):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(apk, flags), 'rb') as input_file:
        s = os.fstat(input_file.fileno())
        need(stat.S_ISREG(s.st_mode) and s.st_nlink == 1 and 0 < s.st_size <= MAX_APK, 'unsafe input APK')
        data = input_file.read(MAX_APK + 1)
    need(len(data) == s.st_size, 'unexpected candidate length')
    out.mkdir(mode=0o700, exist_ok=False)
    (out / 'unsigned.apk').write_bytes(data)
    (out / 'receipt.json').write_bytes(canonical(expected | {'sha256': digest(data), 'bytes': len(data)}))
    return digest(data)


def verify_zip(raw, expected, expected_zip, expected_apk):
    need(DIG.fullmatch(expected_zip) and DIG.fullmatch(expected_apk), 'malformed independent hashes')
    need(0 < len(raw) <= MAX_ZIP and digest(raw) == expected_zip, 'ZIP digest or size mismatch')
    with zipfile.ZipFile(io.BytesIO(raw)) as archive:
        infos = archive.infolist()
        need(len(infos) == 2 and {i.filename for i in infos} == {'unsigned.apk', 'receipt.json'}, 'unexpected ZIP members')
        for info in infos:
            kind = stat.S_IFMT(info.external_attr >> 16)
            need(kind in (0, stat.S_IFREG) and not info.flag_bits & 1, 'unsafe archive entry')
            limit = MAX_APK if info.filename == 'unsigned.apk' else 2048
            need(0 < info.file_size <= limit, 'bad entry size')
        apk = archive.read('unsigned.apk')
        need(digest(apk) == expected_apk, 'APK digest mismatch')
        need(archive.read('receipt.json') == canonical(expected | {'sha256': expected_apk, 'bytes': len(apk)}),
             'source/run/case receipt mismatch')
    return apk


def metadata_ok(meta, expected, number, zip_hash, payload_length):
    run = meta.get('workflow_run') or {}
    need(str(meta.get('id')) == number and meta.get('name') == artifact_name(expected), 'wrong artifact ID/name')
    need(str(run.get('id')) == expected['run_id'] and run.get('head_sha') == expected['workflow_sha'] and
         run.get('head_branch') == 'main', 'wrong workflow run, SHA, or branch')
    need(meta.get('expired') is False and meta.get('digest') == 'sha256:' + zip_hash, 'expired or bad metadata digest')
    need(type(meta.get('size_in_bytes')) is int and 0 < meta['size_in_bytes'] <= MAX_ZIP
         and (payload_length is None or payload_length == meta['size_in_bytes']), 'artifact exceeds budget cap or length changed')


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def bounded_response(response, cap):
    with response:
        data = response.read(cap + 1)
    need(len(data) <= cap, 'response exceeded limit')
    return data


def fetch_artifact(token, number, expected, zip_hash):
    need(NUM.fullmatch(number) and DIG.fullmatch(zip_hash), 'bad artifact handle')
    headers = {'Authorization': 'Bearer ' + token, 'X-GitHub-Api-Version': '2022-11-28',
               'Accept': 'application/vnd.github+json', 'User-Agent': 'OTPanda-a116-fixture'}
    opener = urllib.request.build_opener(NoRedirect)
    url = API + '/artifacts/' + number
    meta = json.loads(bounded_response(opener.open(urllib.request.Request(url, headers=headers), timeout=25), 131072))
    metadata_ok(meta, expected, number, zip_hash, None)
    try:
        with opener.open(urllib.request.Request(url + '/zip', headers=headers), timeout=25):
            raise ValueError('expected GitHub archive redirect')
    except urllib.error.HTTPError as err:
        redirect = err.headers.get('Location', '')
        code = err.code
        err.close()
    from urllib.parse import urlsplit
    target = urlsplit(redirect)
    need(code == 302 and target.scheme == 'https' and target.hostname and not target.username and not target.password
         and target.port in (None, 443)
         and (target.hostname.endswith('.blob.core.windows.net') or target.hostname.endswith('.actions.githubusercontent.com')),
         'unexpected GitHub archive delivery host')
    # Do not send the GitHub token to the signed storage URL. Do not print that URL.
    raw = bounded_response(opener.open(urllib.request.Request(redirect), timeout=70), MAX_ZIP)
    metadata_ok(meta, expected, number, zip_hash, len(raw))
    return raw


def verify_apk_semantics(data, expected):
    control = Path(__file__).resolve().parent
    build_tools = Path(os.environ['ANDROID_HOME']) / 'build-tools' / '36.0.0'
    with tempfile.TemporaryDirectory(prefix='otpanda-a116-unsigned-') as local:
        path = Path(local) / 'candidate.apk'
        path.write_bytes(data)
        subprocess.run(['python3', str(control / 'check_apk.py'), '--aapt', str(build_tools / 'aapt'),
                        '--apk', str(path), '--name', expected['version'], '--code', str(expected['code'])], check=True)
        runpy.run_path(str(control.parent / 'verify-release-apk-flavors.py'))['inspect_apk'](path, expected['flavor'] == 'google')
        signed = subprocess.run([str(build_tools / 'apksigner'), 'verify', str(path)], stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, timeout=30, check=False)
        need(signed.returncode == 1 and b'DOES NOT VERIFY' in signed.stdout, 'not a recognized unsigned APK')


def main():
    p = argparse.ArgumentParser()
    p.add_argument('action', choices=('stage', 'collect'))
    p.add_argument('--apk', type=Path)
    p.add_argument('--out', type=Path)
    a = p.parse_args()
    run_id, attempt, commit = (os.environ[key] for key in ('GITHUB_RUN_ID', 'GITHUB_RUN_ATTEMPT', 'GITHUB_SHA'))
    need(os.environ.get('GITHUB_REPOSITORY') == REPO and os.environ.get('GITHUB_REF') == 'refs/heads/main'
         and os.environ.get('GITHUB_EVENT_NAME') == 'workflow_dispatch' and os.environ.get('GITHUB_RUN_NUMBER') == '1',
         'not the one-shot repository workflow dispatch')
    if a.action == 'stage':
        expected = identity(run_id, attempt, commit, os.environ['MODE'], os.environ['FLAVOR'])
        sha = stage(a.apk, a.out, expected)
        with open(os.environ['GITHUB_OUTPUT'], 'a', encoding='ascii') as stream:
            print('apk_sha=' + sha, file=stream)
            print('artifact_name=' + artifact_name(expected), file=stream)
        return
    token = os.environ['COLLECTOR_TOKEN']
    seen_id, seen_apk = set(), set()
    for mode, flavor in MATRIX:
        key = f'{mode}_{flavor}'.upper()
        number, zip_hash, apk_hash = (os.environ[key + name] for name in ('_ID', '_ZIP', '_APK'))
        need(number not in seen_id and apk_hash not in seen_apk, 'reused artifact or APK')
        seen_id.add(number)
        seen_apk.add(apk_hash)
        expected = identity(run_id, attempt, commit, mode, flavor)
        data = verify_zip(fetch_artifact(token, number, expected, zip_hash), expected, zip_hash, apk_hash)
        verify_apk_semantics(data, expected)
        print(f'PASS {mode}/{flavor} immutable test candidate')
    print('PASS all four; no production signing or collector outputs')


if __name__ == '__main__':
    try:
        main()
    except ValueError as exc:
        raise SystemExit('Fixture gate refused: ' + str(exc)) from None
    except (OSError, KeyError, subprocess.SubprocessError, zipfile.BadZipFile):
        raise SystemExit('Fixture gate refused: missing or invalid transport') from None
