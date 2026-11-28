#!/usr/bin/env python3
"""Fail closed while full-client functionality differs. Not a build-success gate."""
import json
from pathlib import Path
import sys

REQUIRED_TARGETS = frozenset(('web', 'android-google', 'android-fdroid', 'linux', 'macos', 'windows'))
REQUIRED_CAPABILITIES = frozenset(('workspace', 'sign-in', 'entry-delete', 'sharing', 'totp-import', 'totp-export'))


def blockers(document):
    problems = []
    if document.get('schema') != 1:
        problems.append('Unknown capability schema')
    if document.get('publishingPaused') is not False:
        problems.append('Product publishing is paused pending packaged-client parity')
    if set(document.get('requiredTargets', [])) != REQUIRED_TARGETS:
        problems.append('Required client target set was changed')
    if set(document.get('requiredCapabilities', [])) != REQUIRED_CAPABILITIES:
        problems.append('Required workspace capabilities were changed')
    for target in sorted(REQUIRED_TARGETS):
        capabilities = document.get('targets', {}).get(target, {})
        for capability in sorted(REQUIRED_CAPABILITIES):
            status = capabilities.get(capability, 'missing')
            if status != 'qualified':
                problems.append(f'{target}: {capability} is {status}, not packaged-flow qualified')
    # This source inventory cannot certify future binary bytes. Unpausing alone
    # must never turn today's source status into a new candidate qualification.
    if document.get('publishingPaused') is False:
        problems.append('Exact packaged-candidate evidence verifier is not mounted yet; publishing remains blocked')
    return problems


def main():
    path = Path(__file__).with_name('release-capabilities.json')
    problems = blockers(json.loads(path.read_text()))
    if problems:
        for problem in problems:
            print(f'::error::{problem}')
        return 1
    print('Packaged-client capability parity verified')
    return 0


if __name__ == '__main__':
    sys.exit(main())
