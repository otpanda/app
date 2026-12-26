#!/usr/bin/env python3
"""Bridge tracked Android release graph inputs into setup-java's Gradle key."""

import hashlib
import os
import re
from pathlib import Path


CACHE_SCHEMA = 1
RELEASE_GRADLE_INPUTS = (
    # Includes the JDK and Android SDK pins and dependency globs.
    '.github/actions/android-release-gradle/action.yml',
    'pubspec.yaml',
    'pubspec.lock',
    'tool/bootstrap.sh',
    'tool/android_native_overlay.py',
    'tool/android_wrapping_key_overlay.py',
    'tool/android-release-gradle-cache-key.py',
)


def release_flutter_version(root: Path) -> str:
    workflow = (root / '.github/workflows/release.yml').read_text()
    # Read only the top-level release pin; never hash that whole workflow.
    env = re.findall(r'^env:\n((?:  [^\n]*\n)+)', workflow, re.MULTILINE)
    values = re.findall(r'^  FLUTTER_VERSION:[ \t]*([^\n]*)$', env[0], re.MULTILINE) if len(env) == 1 else []
    version = re.fullmatch(r"'([0-9]+\.[0-9]+\.[0-9]+)'", values[0]) if len(values) == 1 else None
    if version is None:
        raise ValueError('Expected one literal stable FLUTTER_VERSION in release.yml top-level env')
    return version[1]


def fingerprint(root: Path, flavor: str, flutter_version: str) -> str:
    if flavor not in ('google', 'fdroid'):
        raise ValueError('Expected google or fdroid Android release flavor')
    entries = [
        f'otpanda-android-release-dependencies-v{CACHE_SCHEMA}',
        f'flutter={flutter_version}',
        f'flavor={flavor}',
    ]
    for name in RELEASE_GRADLE_INPUTS:
        data = (root / name).read_bytes()
        if name == 'pubspec.yaml':
            # App version metadata does not change the dependency graph.
            data = re.sub(rb'^version:[^\n]*(?:\n|$)', b'', data, flags=re.MULTILINE)
        digest = hashlib.sha256(data).hexdigest()
        entries.append(f'{name}={digest}')
    return '\n'.join(entries) + '\n'


if __name__ == '__main__':
    checkout = Path(__file__).resolve().parent.parent
    version = release_flutter_version(checkout)
    content = fingerprint(checkout, os.environ['OTPANDA_RELEASE_FLAVOR'], version)
    # Create once in a fresh checkout. Never reuse an input file from another job.
    with (checkout / '.otpanda-android-release-cache.inputs').open('x') as output:
        output.write(content)
    with Path(os.environ['GITHUB_OUTPUT']).open('a') as outputs:
        outputs.write(f'flutter-version={version}\n')
