"""Check exact files, digest and flavor in this run's two APK artifacts."""
import hashlib
import os
from pathlib import Path
import re
import runpy
import sys


def check_artifact(directory, flavor, suffix):
    apk_name = f'otpanda-android-1.0.0a1.16.{suffix}-{flavor}.apk'
    apk = directory / apk_name
    digest = directory / (apk_name + '.sha256')
    if (directory.is_symlink() or {p.name for p in directory.iterdir()} != {apk.name, digest.name} or
            any(p.is_symlink() or not p.is_file() for p in (apk, digest)) or digest.stat().st_size > 256):
        raise ValueError('unexpected artifact file layout')
    want = re.fullmatch(r'([0-9a-f]{64})  ' + re.escape(apk_name) + r'\n', digest.read_text(encoding='ascii'))
    if not want:
        raise ValueError('wrong checksum format or file target')
    got = hashlib.sha256()
    with apk.open('rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            got.update(chunk)
    if want.group(1) != got.hexdigest():
        raise ValueError('artifact APK checksum mismatch')
    return apk


def main(args):
    if len(args) != 3 or args[0] not in ('google', 'fdroid'):
        raise SystemExit('expected flavor and two artifact directories')
    flavor = args[0]
    inspect_apk = runpy.run_path('tool/verify-release-apk-flavors.py')['inspect_apk']
    pair = {'original': (1, 2), 'fresh': (3, 4)}.get(os.environ.get('A116_PAIR', 'original'))
    if pair is None:
        raise SystemExit('Unknown a1.16 verification pair')
    for directory, suffix in zip(args[1:], pair):
        apk = check_artifact(Path(directory), flavor, suffix)
        inspect_apk(apk, flavor == 'google')
        print(f'PASS a1.16.{suffix} {flavor}: artifact checksum and APK flavor')


if __name__ == '__main__':
    main(sys.argv[1:])
