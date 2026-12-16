"""Apply the temporary desktop runner policy to one exact workflow attempt."""

import json
import os
import re
import subprocess


PLATFORMS = {
    'desktop (ubuntu-24.04, linux)': 'ubuntu-24.04',
    'desktop (windows-latest, windows)': 'windows-latest',
    'desktop (macos-latest, macos)': 'macos-latest',
}
MAC = 'desktop (macos-latest, macos)'


def confirmed_never_started_mac(payload, run_id, attempt):
    """Require one complete, unambiguous row for each expected matrix leg."""
    if not isinstance(payload, dict):
        return False
    jobs = payload.get('jobs')
    if not isinstance(jobs, list) or payload.get('total_count') != len(jobs):
        return False
    rows = {}
    for job in jobs:
        if not isinstance(job, dict) or not isinstance(job.get('name'), str):
            return False
        name = job['name']
        if name not in PLATFORMS:
            continue
        # Attempt-specific listing may carry over real results from an older
        # attempt when a single leg is re-run. Never combine separate listings.
        job_attempt = job.get('run_attempt')
        if (name in rows or job.get('run_id') != run_id or
                type(job_attempt) is not int or not 1 <= job_attempt <= attempt or
                job.get('status') != 'completed' or
                job.get('labels') != [PLATFORMS[name]]):
            return False
        rows[name] = job
    if rows.keys() != PLATFORMS.keys():
        return False
    if any(row.get('conclusion') != 'success' for name, row in rows.items() if name != MAC):
        return False
    mac = rows[MAC]
    if not {'runner_id', 'runner_name', 'steps'} <= mac.keys():
        return False
    runner_id = mac['runner_id']
    return (
        mac.get('conclusion') == 'cancelled'
        and (runner_id is None or (type(runner_id) is int and runner_id == 0))
        and mac['runner_name'] in (None, '')
        and mac['steps'] == []
    )


def main():
    result = os.environ.get('DESKTOP_MATRIX_RESULT')
    if result == 'success':
        print('All desktop legs passed.')
        return 0
    # Hosted runner capacity expiry has produced 'abandoned' in needs,
    # while the official jobs record reports the Mac leg as cancelled.
    # None of these matrix strings is itself evidence for the exception.
    if result not in ('failure', 'cancelled', 'abandoned'):
        print('::error::Desktop matrix did not produce a verdict that can be waived.')
        return 1
    try:
        repo = os.environ['GITHUB_REPOSITORY']
        run_id = int(os.environ['GITHUB_RUN_ID'])
        attempt = int(os.environ['GITHUB_RUN_ATTEMPT'])
        if not re.fullmatch(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', repo) or min(run_id, attempt) < 1:
            raise ValueError('Invalid workflow identity')
        response = subprocess.run(
            ['gh', 'api', f'repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100'],
            capture_output=True, text=True, check=True, timeout=30,
        )
        payload = json.loads(response.stdout)
    except (KeyError, ValueError, OSError, subprocess.SubprocessError):
        print('::error::Could not verify desktop jobs for this exact workflow attempt.')
        return 1
    # TODO(#595): require macOS success again when native desktop validation
    # begins. Remove this exception from both verification and release.
    if confirmed_never_started_mac(payload, run_id, attempt):
        print('::warning::macOS was canceled before any runner was assigned or steps ran. Linux and Windows passed. This desktop verdict does not require a Mac rerun.')
        return 0
    print('::error::Desktop did not pass and a never-started Mac cancellation was not proven.')
    return 1


if __name__ == '__main__':
    raise SystemExit(main())
