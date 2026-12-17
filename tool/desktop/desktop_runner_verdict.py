"""Apply the temporary desktop runner policy to one exact workflow attempt."""

import json
import os
import re
import subprocess
from pathlib import Path


PLATFORMS = {
    'desktop (ubuntu-24.04, linux)': 'ubuntu-24.04',
    'desktop (windows-latest, windows)': 'windows-latest',
    'desktop (macos-latest, macos)': 'macos-latest',
}
MAC = 'desktop (macos-latest, macos)'
ACQUISITION_FAILURE = (
    'the job was not acquired by runner of type hosted even after multiple attempts'
)
CAPACITY_NOTICE = (
    'due to capacity constraints, jobs targeting macos arm64 runners '
    'may experience longer queue times'
)


def unassigned_mac_job(payload, repo, run_id, attempt):
    """Require one complete, unambiguous row for each expected matrix leg."""
    if not isinstance(payload, dict):
        return None
    jobs = payload.get('jobs')
    if not isinstance(jobs, list) or payload.get('total_count') != len(jobs):
        return None
    rows = {}
    for job in jobs:
        if not isinstance(job, dict) or not isinstance(job.get('name'), str):
            return None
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
            return None
        rows[name] = job
    if rows.keys() != PLATFORMS.keys():
        return None
    if any(row.get('conclusion') != 'success' for name, row in rows.items() if name != MAC):
        return None
    mac = rows[MAC]
    if not {'runner_id', 'runner_name', 'steps'} <= mac.keys():
        return None
    runner_id = mac['runner_id']
    job_id = mac.get('id')
    if (
        type(job_id) is int and job_id > 0
        and mac.get('check_run_url') == f'https://api.github.com/repos/{repo}/check-runs/{job_id}'
        and mac['run_attempt'] == attempt
        and mac.get('conclusion') == 'cancelled'
        and (runner_id is None or (type(runner_id) is int and runner_id == 0))
        and mac['runner_name'] in (None, '')
        and mac['steps'] == []
    ):
        return job_id
    return None



def has_hosted_acquisition_failure(annotations):
    # A generic capacity notice can appear on a manually cancelled job too.
    # Require the failed-acquisition annotation for this exact raw check.
    if (not isinstance(annotations, list) or not 0 < len(annotations) < 100
            or any(not isinstance(row, dict) for row in annotations)):
        return False
    acquisition_failed = False
    for row in annotations:
        level, text = row.get('annotation_level'), row.get('message')
        if not isinstance(text, str):
            return False
        normalized = text.strip().lower().rstrip('.')
        if level == 'failure' and normalized == ACQUISITION_FAILURE:
            acquisition_failed = True
        elif level != 'notice' or normalized != CAPACITY_NOTICE:
            # Unknown/malformed annotations could be a conflicting reason.
            # Keep the exception limited to the proven acquisition outcome.
            return False
    return acquisition_failed


def api(path):
    response = subprocess.run(
        ['gh', 'api', path], capture_output=True, text=True, check=True, timeout=30,
    )
    return json.loads(response.stdout)


def summary(text):
    path = os.environ.get('GITHUB_STEP_SUMMARY')
    if path:
        with Path(path).open('a', encoding='utf-8') as handle:
            handle.write(text + '\n')


def main():
    result = os.environ.get('DESKTOP_MATRIX_RESULT')
    if result == 'success':
        summary('Desktop coverage: macOS, Windows and Linux passed.')
        print('All desktop legs passed.')
        return 0
    # A capacity cancellation may leave any of these aggregate results.
    # The aggregate alone does not prove a capacity cancellation.
    if result not in ('failure', 'cancelled', 'abandoned'):
        print('::error::Desktop matrix did not pass.')
        return 1
    try:
        repo = os.environ['GITHUB_REPOSITORY']
        run_id = int(os.environ['GITHUB_RUN_ID'])
        attempt = int(os.environ['GITHUB_RUN_ATTEMPT'])
        if not re.fullmatch(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+', repo) or min(run_id, attempt) < 1:
            raise ValueError('Invalid workflow identity')
        root = f'repos/{repo}'
        jobs = api(f'{root}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100')
        mac_id = unassigned_mac_job(jobs, repo, run_id, attempt)
        if mac_id is not None and has_hosted_acquisition_failure(
                api(f'{root}/check-runs/{mac_id}/annotations?per_page=100')):
            job = f'https://github.com/{repo}/actions/runs/{run_id}/job/{mac_id}'
            summary('**macOS did not run; coverage unverified.** '
                    f'[The Mac job]({job}) could not acquire a hosted runner. '
                    'Linux and Windows passed. This does not block the desktop gate. '
                    'Mac will be checked on the next normally scheduled job; '
                    'no extra retry was scheduled.')
            print('::warning::macOS did not run; coverage unverified. '
                  'No hosted runner acquired the job. Linux and Windows passed. '
                  'Mac will be checked on the next normally scheduled job.')
            return 0
    except (KeyError, ValueError, OSError, subprocess.SubprocessError):
        print('::error::Could not verify desktop jobs or runner capacity for this exact workflow attempt.')
        return 1
    print('::error::Desktop did not pass and hosted macOS runner acquisition failure was not proven.')
    return 1


if __name__ == '__main__':
    raise SystemExit(main())
