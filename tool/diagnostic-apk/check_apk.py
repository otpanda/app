#!/usr/bin/env python3
"""Verify package/version/disposition. Apply only after build provenance passes."""
import argparse
from pathlib import Path
import re
import subprocess
import sys


def check(aapt, apk, version_name, version_code, package='app.otpanda'):
    badging = subprocess.check_output([aapt, 'dump', 'badging', apk], text=True)
    manifest = subprocess.check_output([aapt, 'dump', 'xmltree', apk, 'AndroidManifest.xml'], text=True)
    match = re.search(r"^package: name='([^']+)' versionCode='([0-9]+)' versionName='([^']+)'", badging, re.M)
    if not match or match.groups() != (package, str(version_code), version_name):
        raise ValueError('wrong package or version')
    if 'application-debuggable' in badging:
        raise ValueError('debuggable APK')
    for line in manifest.splitlines():
        if re.search(r'\b(?:android:)?(?:debuggable|testOnly)\([^)]+\)\s*=', line):
            if not re.search(r'=\(type 0x12\)0x0+\s*$', line):
                raise ValueError('debuggable, test-only or unverified APK flag')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--aapt', required=True)
    parser.add_argument('--apk', type=Path, required=True)
    parser.add_argument('--name', required=True)
    parser.add_argument('--code', required=True)
    args = parser.parse_args()
    try:
        check(args.aapt, args.apk, args.name, args.code)
    except (ValueError, OSError, subprocess.SubprocessError):
        print('Refused diagnostic APK manifest.', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
