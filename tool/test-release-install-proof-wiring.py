#!/usr/bin/env python3
"""Guard the release pipeline's binding between a successful Android install
acceptance and the APK publication (Ref #594).

v1.0.0a1.17 published without APKs: the installed-upgrade job failed once and
then passed on a retry, and the publisher attached the earlier attempt's
incomplete proof archive instead of the successful retry's. The pipeline now
depends on four properties:

  1. the proof is uploaded only when the acceptance passed, under a name that
     carries the run attempt;
  2. a failed attempt's diagnostics go to a differently named artifact, so a
     retry never shares a name with the failure it replaces;
  3. the publisher takes the exact proof artifact ID the successful job
     reported, never a name or a pattern;
  4. the publisher checks the APK bytes against that proof before uploading.

The artifact selection itself happens in GitHub's artifact API, which a local
script cannot exercise, so these checks pin the wiring that made the wrong
archive possible. The byte-binding refusal itself is covered by
tool/release-android-publish-proof.sh and its self-test.

Every rule below is also run against a deliberately broken copy of the
workflow, so a rule that has stopped testing anything fails this self-test
instead of passing quietly.
"""
import fnmatch
import re
import sys
from pathlib import Path

WORKFLOW = Path(__file__).resolve().parent.parent / '.github' / 'workflows' / 'release.yml'

APK_DOWNLOAD_PATTERN = 'release-android-*'
PROOF_ARTIFACT_PREFIX = 'actual-release-android-installed-proof-'
DIAGNOSTICS_ARTIFACT_PREFIX = 'android-installed-diagnostics-'
STEP_ID = 'upload-installed-proof'
PROOF_CHECK_SCRIPT = 'tool/release-android-publish-proof.sh'
RUN_ATTEMPT = '${{ github.run_attempt }}'
OUTPUT_LINE = 'proof-artifact-id: ${{ steps.%s.outputs.artifact-id }}' % STEP_ID
NEEDS_PROOF = '${{ needs.android-installed.outputs.proof-artifact-id }}'

JOB_KEY = re.compile(r'^  [A-Za-z0-9_.-]+:\s*$')
STEP_KEY = '      - '
FIELD = re.compile(r'^(\s+)([A-Za-z0-9_.-]+):\s*(\S.*?)\s*$')
STEP_ID_REFERENCE = re.compile(r'steps\.([A-Za-z0-9_-]+)\.outputs\.artifact-id')


def job_block(lines, job):
    """The lines of one top-level job, without the jobs that follow it."""
    start = None
    for index, line in enumerate(lines):
        if line.rstrip() == '  %s:' % job:
            start = index
            break
    if start is None:
        return None
    block = [lines[start]]
    for line in lines[start + 1:]:
        if JOB_KEY.match(line) or (line.strip() and not line.startswith(' ')):
            break
        block.append(line)
    return block


def steps(job_lines):
    """Split a job's lines into steps, each starting at its `- name:` line."""
    result = []
    current = None
    for line in job_lines[1:]:
        if line.startswith(STEP_KEY):
            if current is not None:
                result.append(current)
            current = [line]
        elif current is not None:
            current.append(line)
    if current is not None:
        result.append(current)
    return result


def step_named(job_lines, name):
    for step in steps(job_lines):
        first = step[0][len(STEP_KEY):].strip()
        if first == 'name: %s' % name:
            return step
    return None


def field(step_lines, key, skip_first=False):
    """The first value of `key:` inside a step (or inside its `with:` block)."""
    for line in step_lines[1 if skip_first else 0:]:
        match = FIELD.match(line)
        if match and match.group(2) == key:
            return match.group(3)
    return None


def step_id(step_lines):
    return field(step_lines, 'id')


def artifact_name(step_lines):
    """The artifact name, which is the `name:` inside the step's `with:` block."""
    return field(step_lines, 'name', skip_first=True)


def condition(step_lines):
    return field(step_lines, 'if')


def check_workflow(text):
    """Every problem with the proof-to-publication wiring, in plain words."""
    problems = []
    lines = text.splitlines()
    installed = job_block(lines, 'android-installed')
    publish = job_block(lines, 'android-publish')
    if installed is None:
        return ['the android-installed job is missing']
    if publish is None:
        return ['the android-publish job is missing']

    # The successful job reports the exact proof artifact it uploaded.
    if OUTPUT_LINE not in '\n'.join(installed):
        problems.append('android-installed does not expose the successful proof artifact ID as an output')
    else:
        reported = STEP_ID_REFERENCE.search(OUTPUT_LINE).group(1)
        proof = step_named(installed, 'Upload successful installed proof')
        if proof is None:
            problems.append('the successful installed proof upload step is missing')
        elif step_id(proof) != reported:
            problems.append('the proof output reads step %r but the upload step is %r' % (reported, step_id(proof)))

    proof = step_named(installed, 'Upload successful installed proof')
    if proof is not None:
        if step_id(proof) != STEP_ID:
            problems.append('the proof upload step is not identified as %r' % STEP_ID)
        if condition(proof) != '${{ success() }}':
            problems.append('the proof upload is not limited to a successful acceptance (if: %s)' % condition(proof))
        name = artifact_name(proof)
        if name != PROOF_ARTIFACT_PREFIX + RUN_ATTEMPT:
            problems.append('the proof artifact is named %r, not the run-attempt-qualified name' % name)
        elif fnmatch.fnmatch(name.replace(RUN_ATTEMPT, '1'), APK_DOWNLOAD_PATTERN):
            problems.append('the proof artifact name matches the APK download pattern %r' % APK_DOWNLOAD_PATTERN)
        if field(proof, 'path') != 'repair-out':
            problems.append('the proof upload no longer uploads repair-out')
        if field(proof, 'if-no-files-found') != 'error':
            problems.append('the proof upload would pass with no proof files')

    diagnostics = step_named(installed, 'Keep diagnostics from unsuccessful install attempts')
    if diagnostics is None:
        problems.append('the unsuccessful-attempt diagnostics step is missing')
    else:
        if condition(diagnostics) != '${{ always() && !success() }}':
            problems.append('the diagnostics upload is not limited to unsuccessful attempts (if: %s)' % condition(diagnostics))
        name = artifact_name(diagnostics)
        if name is None or not name.startswith(DIAGNOSTICS_ARTIFACT_PREFIX):
            problems.append('the diagnostics artifact is named %r, so a retry can share the name of the failure it replaces' % name)
        elif RUN_ATTEMPT not in name:
            problems.append('the diagnostics artifact name is not qualified by run attempt')
        elif fnmatch.fnmatch(name.replace(RUN_ATTEMPT, '1'), APK_DOWNLOAD_PATTERN):
            problems.append('the diagnostics artifact name matches the APK download pattern %r' % APK_DOWNLOAD_PATTERN)

    # The publisher waits on the acceptance and selects the proof by ID.
    needs = re.search(r'^\s+needs: (.*)$', '\n'.join(publish), re.M)
    needed = set(re.findall(r'[A-Za-z0-9_-]+', needs.group(1))) if needs else set()
    for required in ('android', 'android-installed'):
        if required not in needed:
            problems.append('android-publish no longer waits on %r (needs: %s)' % (required, needs.group(1) if needs else ''))

    publish_text = '\n'.join(publish)
    if not re.search(r'^\s+pattern: %s\s*$' % re.escape(APK_DOWNLOAD_PATTERN), publish_text, re.M):
        problems.append('android-publish no longer downloads the APKs by %r, so this guard checks the wrong pattern' % APK_DOWNLOAD_PATTERN)
    if field(step_lines=publish, key='PROOF_ARTIFACT_ID') != NEEDS_PROOF:
        problems.append('android-publish does not read the proof artifact ID the successful job reported')
    if '=~ ^[1-9][0-9]*$' not in publish_text:
        problems.append('android-publish no longer refuses a missing or non-numeric proof artifact ID')

    proof_downloads = [
        step for step in steps(publish)
        if field(step, 'artifact-ids') == NEEDS_PROOF
    ]
    if not proof_downloads:
        problems.append('android-publish does not download the proof by exact artifact ID')
    for step in steps(publish):
        name = artifact_name(step)
        if name is not None and 'proof' in name:
            problems.append('android-publish selects the proof by name %r instead of by artifact ID' % name)

    byte_check = None
    upload = None
    for index, step in enumerate(steps(publish)):
        text_of_step = '\n'.join(step)
        if PROOF_CHECK_SCRIPT in text_of_step:
            byte_check = index
        if 'gh release upload' in text_of_step:
            upload = index
    if byte_check is None:
        problems.append('android-publish no longer checks the APK bytes against the install proof')
    if upload is None:
        problems.append('android-publish no longer uploads the release assets')
    if byte_check is not None and upload is not None and byte_check > upload:
        problems.append('android-publish uploads the APKs before checking them against the install proof')

    return problems


# Each mutation undoes one property above. A mutation that the checker no
# longer notices means that rule has stopped testing anything.
MUTATIONS = [
    (
        'proof uploaded even when the acceptance failed',
        '        id: upload-installed-proof\n        if: ${{ success() }}',
        '        id: upload-installed-proof\n        if: ${{ always() }}',
    ),
    (
        'proof artifact name loses the run attempt',
        '          name: %s%s' % (PROOF_ARTIFACT_PREFIX, RUN_ATTEMPT),
        '          name: %s' % PROOF_ARTIFACT_PREFIX.rstrip('-'),
    ),
    (
        'proof output reads a step that does not exist',
        '        id: upload-installed-proof',
        '        id: upload-proof',
    ),
    (
        'proof downloaded by name instead of by artifact ID',
        '          artifact-ids: %s' % NEEDS_PROOF,
        '          name: %s%s' % (PROOF_ARTIFACT_PREFIX, RUN_ATTEMPT),
    ),
    (
        'missing proof ID no longer refused',
        'if [[ ! $PROOF_ARTIFACT_ID =~ ^[1-9][0-9]*$ ]]; then',
        'if false; then',
    ),
    (
        'diagnostics also uploaded when the acceptance passed',
        '      - name: Keep diagnostics from unsuccessful install attempts\n        if: ${{ always() && !success() }}',
        '      - name: Keep diagnostics from unsuccessful install attempts\n        if: ${{ always() }}',
    ),
    (
        'diagnostics artifact shares the APK download pattern',
        '          name: %s%s' % (DIAGNOSTICS_ARTIFACT_PREFIX, RUN_ATTEMPT),
        '          name: release-android-installed-diagnostics-%s' % RUN_ATTEMPT,
    ),
    (
        'publisher stops waiting on the install acceptance',
        '    needs: [android, android-installed]',
        '    needs: [android]',
    ),
    (
        'APK bytes no longer checked against the proof',
        'bash proof-tooling/tool/release-android-publish-proof.sh',
        'true',
    ),
]


def mutate(text, old, new):
    if text.count(old) != 1:
        raise SystemExit('mutation target %r appears %d times, so it cannot pin one line' % (old, text.count(old)))
    return text.replace(old, new)


def main():
    text = WORKFLOW.read_text(encoding='utf-8')
    problems = check_workflow(text)
    if problems:
        for problem in problems:
            print('FAIL %s' % problem)
        return 1
    for label, old, new in MUTATIONS:
        if not check_workflow(mutate(text, old, new)):
            print('FAIL the mutation %r went undetected, so that rule tests nothing' % label)
            return 1
    print('PASS release install-proof wiring holds, and all %d counterfactuals are detected' % len(MUTATIONS))
    return 0


if __name__ == '__main__':
    sys.exit(main())
