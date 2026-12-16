#!/usr/bin/env python3
"""Select and fetch only immutable, checksum-bound public Android fixtures."""
import hashlib
import http.client
import json
import os
import re
import signal
import sys
import time
import urllib.error
import urllib.request
from urllib.parse import parse_qs, urlencode, urlparse
from pathlib import Path

API = 'https://api.github.com/repos/otpanda/app'
RELEASE = 'https://github.com/otpanda/app/releases/download'
TAG = re.compile(r'v[0-9]+\.[0-9]+\.[0-9]+(?:[+._-]?[A-Za-z][A-Za-z0-9+._-]*)?\Z')
SHA = re.compile(r'[0-9a-f]{64}\Z')
READ_WALL_SECONDS = 45
TRANSIENT_HTTP = {429, 502, 503, 504}
SUFFIXES = ('', '-nogoogle')


def require(condition, message):
    if not condition:
        raise ValueError(message)


def retry_read(label, operation, sleep=time.sleep):
    """Retry only an allowlisted read failure. Integrity checks stay outside."""
    for attempt in range(1, 4):
        started = time.monotonic()
        try:
            result = operation()
        except (OSError, http.client.HTTPException) as error:
            transient = (
                isinstance(error, urllib.error.HTTPError) and error.code in TRANSIENT_HTTP
            ) or isinstance(error, (TimeoutError, ConnectionResetError, http.client.IncompleteRead)) or (
                isinstance(error, urllib.error.URLError) and
                isinstance(error.reason, (TimeoutError, ConnectionResetError))
            )
            cause = f'HTTP {error.code}' if isinstance(error, urllib.error.HTTPError) else type(error).__name__
            print(f'{label}: attempt {attempt}/3 failed: {cause}; transient={transient}; elapsed={time.monotonic()-started:.2f}s', file=sys.stderr, flush=True)
            if not transient or attempt == 3:
                raise
            delay = attempt * 2
            if isinstance(error, urllib.error.HTTPError) and error.headers:
                retry_after = error.headers.get('Retry-After')
                if retry_after is not None:
                    if not retry_after.isdecimal() or int(retry_after) > 8:
                        raise
                    delay = max(delay, int(retry_after))
            sleep(delay)
        else:
            print(f'{label}: attempt {attempt}/3 succeeded; elapsed={time.monotonic()-started:.2f}s', flush=True)
            return result


def fixture_request(url, *, catalogue=False):
    request = urllib.request.Request(url, headers={'User-Agent': 'otpanda-release-android-gate'})
    if catalogue:
        parsed = urlparse(url)
        require((parsed.scheme, parsed.netloc, parsed.path) ==
                ('https', 'api.github.com', '/repos/otpanda/app/releases') and
                not parsed.params and not parsed.fragment,
                'refusing authentication for a non-catalogue URL')
        token = os.environ.get('OTPANDA_RELEASE_CATALOGUE_TOKEN')
        if token:
            # urllib omits unredirected headers on every redirect, even to a
            # new origin. Browser/stored APK and checksum URLs never get it.
            request.add_unredirected_header('Authorization', 'Bearer ' + token)
    return request


def read_url(url, limit, destination=None, headers=False, *, catalogue=False):
    # This reader runs only on the Linux release runner. The wall deadline
    # bounds URL setup/redirects and a continuous slow-drip response as well
    # as reads that time out; urllib's socket timeout alone does not do so.
    def alarm(_signum, _frame):
        raise TimeoutError('HTTP attempt wall deadline')

    request = fixture_request(url, catalogue=catalogue)
    previous_alarm = signal.signal(signal.SIGALRM, alarm)
    signal.setitimer(signal.ITIMER_REAL, READ_WALL_SECONDS)
    try:
        with urllib.request.urlopen(request, timeout=12) as response:
            count = 0
            chunks = []
            out = open(destination, 'wb') if destination else None
            try:
                while True:
                    chunk = response.read(128 * 1024)
                    if not chunk:
                        break
                    count += len(chunk)
                    require(count <= limit, 'response exceeds the declared gate bound')
                    if out is None:
                        chunks.append(chunk)
                    else:
                        out.write(chunk)
                length = response.headers.get('Content-Length')
                if length is not None and length.isdecimal() and count != int(length):
                    raise http.client.IncompleteRead(b'', int(length) - count)
                data = b''.join(chunks)
                return (data, response.headers.get('Link', '')) if headers else data
            finally:
                if out is not None:
                    out.close()
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous_alarm)


def metadata(path, label):
    raw = retry_read(label, lambda: read_url(API + path, 3 * 1024 * 1024))
    return json.loads(raw)


CATALOGUE_PAGES = 8
CATALOGUE_PAGE_SIZE = 100


def catalogue(page_size=CATALOGUE_PAGE_SIZE, page_limit=CATALOGUE_PAGES):
    """Traverse every page or fail; never select from a truncated catalogue."""
    collected = []
    seen = set()
    for page in range(1, page_limit + 1):
        url = f'{API}/releases?per_page={page_size}&page={page}'
        payload, links = retry_read(f'public release catalogue page {page}', lambda: read_url(url, 8 * 1024 * 1024, headers=True, catalogue=True))
        rows = json.loads(payload)
        require(isinstance(rows, list) and len(rows) <= page_size, 'unexpected release catalogue page')
        for row in rows:
            require(row['id'] not in seen, 'unstable duplicate release during pagination')
            seen.add(row['id'])
            collected.append(row)
        parts = [value.strip() for value in links.split(',')] if links else []
        require(all(re.fullmatch(r'<https://[^>]+>;\s*rel="[a-z]+"', item) for item in parts), 'unrecognized GitHub pagination header')
        next_links = [item.split('>', 1)[0][1:] for item in parts if item.endswith('rel="next"')]
        if not next_links:
            # A full page without next could be a complete exact multiple or a
            # truncated/missing Link. Require an explicit final short/empty page.
            if len(rows) < page_size:
                return collected
        else:
            require(len(next_links) == 1, 'ambiguous release catalogue pagination')
            target = urlparse(next_links[0])
            query = parse_qs(target.query)
            # GitHub also returns its repository-ID route in Link. We do not
            # request that external URL; it only proves the next page number.
            require(target.scheme == 'https' and target.netloc == 'api.github.com' and query.get('page') == [str(page + 1)] and query.get('per_page') == [str(page_size)], 'unexpected release catalogue next page')
            require(len(rows) == page_size, 'short release catalogue page with a successor')
    raise ValueError('release catalogue exceeds bounded complete scan; no predecessor selected')


def stable_catalogue():
    # Two complete bounded reads must agree on every release's identity,
    # publication state, and Android assets; reject visible churn in traversal.
    releases = catalogue()
    def footprint(items):
        return {r['id']: (r['tag_name'], r['draft'], r.get('published_at'), tuple(sorted(
            (a['id'], a['name'], a.get('digest'), a.get('state')) for a in r['assets']
            if a['name'].endswith(('.apk', '.apk.sha256'))))) for r in items}
    require(footprint(releases) == footprint(catalogue()), 'release catalogue changed between complete reads')
    return releases


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(128 * 1024), b''):
            value.update(chunk)
    return value.hexdigest()


def download(url, path, limit):
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name(path.name + '.partial')
    try:
        retry_read(path.name, lambda: read_url(url, limit, temp))
        temp.replace(path)
    finally:
        temp.unlink(missing_ok=True)


def release_names(tag):
    return [f'otpanda-android{suffix}-{tag}.apk' for suffix in SUFFIXES]


def android_assets(release):
    names = release_names(release['tag_name'])
    assets = release['assets']
    rows = {asset['name']: asset for asset in assets}
    require(len(rows) == len(assets), 'duplicate release asset names')
    return names, rows


def select_previous(releases, current_tag, current_id, confirm_no_apks=lambda _: None):
    # Results normally arrive newest-first by creation, which is NOT publication
    # order. Sort the bounded catalogue by actual publication, excluding fixtures.
    visible = [r for r in releases if not r['draft'] and r.get('published_at') and TAG.fullmatch(r['tag_name'])]
    require(len({r['id'] for r in visible}) == len(visible), 'duplicate release identities')
    visible.sort(key=lambda r: (r['published_at'], r['id']), reverse=True)
    require(visible and visible[0]['tag_name'] == current_tag and visible[0]['id'] == current_id, 'current release is not the most recently published version in the bounded catalogue')
    for release in visible[1:]:
        names, rows = android_assets(release)
        android_named = [name for name in rows if name.startswith('otpanda-android') and (name.endswith('.apk') or name.endswith('.apk.sha256'))]
        if not android_named:
            confirm_no_apks(release)
            continue
        require(set(android_named) == {name + ending for name in names for ending in ('', '.sha256')}, 'previous release has incomplete or unexpected Android assets; cannot safely select a base')
        return release
    raise ValueError('no previous Android release pair in the bounded catalogue')


def confirm_previous_without_apks(release):
    # Do not mistake an older release whose Android jobs are still building
    # for a finished web/desktop-only release. Stay read-only and fail closed.
    tag = release['tag_name']
    query = urlencode({'event': 'release', 'branch': tag, 'per_page': 20})
    runs = metadata('/actions/workflows/release.yml/runs?' + query, tag + ' release status')
    matching = [run for run in runs['workflow_runs'] if run['head_branch'] == tag and run['event'] == 'release']
    require(len(matching) == 1 and matching[0]['status'] == 'completed' and not runs.get('total_count', 1) > 20, f'cannot prove the earlier no-APK release has settled: {tag}')
    jobs = metadata(f"/actions/runs/{int(matching[0]['id'])}/jobs?per_page=30", tag + ' publish job status')
    publish = [job for job in jobs['jobs'] if job['name'] == 'android-publish']
    require(len(publish) == 1 and publish[0]['status'] == 'completed' and publish[0]['conclusion'] in {'failure', 'skipped', 'cancelled'}, f'cannot confirm why Android assets are absent: {tag}')
    current_metadata = metadata('/releases/tags/' + tag, tag + ' asset readback')
    require(current_metadata['id'] == release['id'] and not any(asset['name'].startswith('otpanda-android') and (asset['name'].endswith('.apk') or asset['name'].endswith('.apk.sha256')) for asset in current_metadata['assets']), f'previous APK assets changed while checking: {tag}')
    print(f'{tag}: terminal Android publication {publish[0]["conclusion"]}; no APKs, using earlier complete Android release', flush=True)


def expected_asset(release, rows, name):
    asset = rows[name]
    uri = RELEASE + '/' + release['tag_name'] + '/' + name
    value = asset.get('digest') or ''
    require(asset['state'] == 'uploaded' and asset['browser_download_url'] == uri and value.startswith('sha256:') and SHA.fullmatch(value[7:]), f'unverified GitHub asset: {name}')
    return asset['id'], uri, value[7:]


def previous(release, out):
    tag = release['tag_name']
    names, rows = android_assets(release)
    identities = []
    for name in names:
        aid, uri, want = expected_asset(release, rows, name)
        sid, checksum_uri, checksum_hash = expected_asset(release, rows, name + '.sha256')
        checksum_file, apk = out / (name + '.sha256'), out / name
        download(checksum_uri, checksum_file, 512)
        require(digest(checksum_file) == checksum_hash, f'checksum asset digest mismatch: {name}')
        require(checksum_file.read_bytes() == f'{want}  {name}\n'.encode(), f'published SHA-256 manifest mismatch: {name}')
        download(uri, apk, 200 * 1024 * 1024)
        require(digest(apk) == want, f'APK digest mismatch: {name}')
        identities.append({'name': name, 'asset_id': aid, 'checksum_asset_id': sid, 'sha256': want})
    return {'release_id': release['id'], 'tag': tag, 'assets': identities}


def legacy():
    base = RELEASE + '/qualification-fixtures-2026-11-26/'
    for flavor in ('google', 'fdroid'):
        download(base + f'original-alpha6-{flavor}.apk', Path(f'original-alpha6/otpanda-android-{flavor}-native-candidate.apk'), 200 * 1024 * 1024)
    download(base + 'broken-alpha7-google.apk', Path('broken-alpha7.apk'), 200 * 1024 * 1024)
    for v in range(12, 16):
        for flavor in ('google', 'fdroid'):
            download(RELEASE + f'/v0.1.0-alpha.{v}/otpanda-android-{flavor}-v0.1.0-alpha.{v}.apk', Path(f'previous-alpha{v}/{flavor}.apk'), 200 * 1024 * 1024)


def main():
    current = os.environ['GITHUB_REF_NAME']
    require(TAG.fullmatch(current), 'unsupported release-tag shape for prior Android selection')
    event = json.loads(Path(os.environ['GITHUB_EVENT_PATH']).read_text())['release']
    require(event['tag_name'] == current, 'release event tag mismatch')
    releases = stable_catalogue()
    out = Path('immediate-base')
    out.mkdir(exist_ok=True)
    prior = previous(select_previous(releases, current, event['id'], confirm_previous_without_apks), out)
    (out / 'prior-release.json').write_text(json.dumps(prior, indent=2) + '\n')
    (out / 'tag.txt').write_text(prior['tag'] + '\n')
    print(json.dumps(prior), flush=True)
    legacy()


if __name__ == '__main__':
    main()
