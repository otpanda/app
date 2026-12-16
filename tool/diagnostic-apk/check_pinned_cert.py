"""Local-only verifier. Pin is public and must come from protected control source."""
import argparse
import hashlib
import hmac
from pathlib import Path
import re
import subprocess


def canonical(pin):
    pin = pin.strip().lower()
    if ':' in pin and not re.fullmatch(r'[0-9a-f]{2}(?::[0-9a-f]{2}){31}', pin):
        raise ValueError('invalid fingerprint formatting')
    pin = pin.replace(':', '')
    if not re.fullmatch(r'[0-9a-f]{64}', pin):
        raise ValueError('expected one SHA-256 certificate fingerprint')
    return pin


def check_der(pin, der):
    if not der or not hmac.compare_digest(canonical(pin), hashlib.sha256(der).hexdigest()):
        raise ValueError('keystore certificate does not match the owner pin')


def check_apk_report(pin, stdout):
    digests = re.findall(r'^Signer #([0-9]+) certificate SHA-256 digest: ([0-9a-fA-F:]+)\s*$', stdout, re.M)
    if (len(digests) != 1 or digests[0][0] != '1' or
            re.findall(r'^Number of signers: ([0-9]+)$', stdout, re.M) != ['1'] or
            re.findall(r'^Verified using v2 scheme \(APK Signature Scheme v2\): (true|false)$', stdout, re.M) != ['true'] or
            not hmac.compare_digest(canonical(pin), canonical(digests[0][1]))):
        raise ValueError('APK signature evidence did not match exactly one pinned v2 signer')


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--pin', required=True, type=Path)
    mode = p.add_mutually_exclusive_group(required=True)
    mode.add_argument('--der', type=Path)
    mode.add_argument('--apk', type=Path)
    p.add_argument('--apksigner', type=Path)
    a = p.parse_args()
    pin = a.pin.read_text(encoding='ascii')
    try:
        if a.der:
            check_der(pin, a.der.read_bytes())
        else:
            if not a.apksigner or not a.apksigner.is_absolute():
                raise ValueError('absolute pinned SDK tool path required')
            result = subprocess.run([str(a.apksigner), 'verify', '--verbose', '--print-certs', str(a.apk)],
                                    capture_output=True, text=True, check=True)
            check_apk_report(pin, result.stdout)
    except (ValueError, OSError, subprocess.SubprocessError):
        p.exit(1, 'Refused certificate or APK verification.\n')


if __name__ == '__main__':
    main()
