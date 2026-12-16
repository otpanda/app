#!/usr/bin/env python3
"""Local, test-only all-four gate. No archive extraction, upload, signing or secrets."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat

SOURCES = {
    'status': ('e5e29829385e0c5e68c8e994cc40ca7bd165fe2a', '9.0.0-fixture-status', 99001),
    'clean': ('1d7fd37c2ad6c737d40034c9e2f20ff8f2526c95', '9.0.0-fixture-clean', 99002),
}
MATRIX = tuple((mode, flavor) for mode in SOURCES for flavor in ('google', 'fdroid'))
LIMIT = 256 * 1024 * 1024
FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK


def expect(condition, reason):
    if not condition:
        raise ValueError(reason)


def expected(run, mode, flavor):
    expect(re.fullmatch(r'[0-9]+:[0-9]+:[0-9a-f]{40}', run), 'bad run/attempt/control SHA')
    expect((mode, flavor) in MATRIX, 'not one of the four required cases')
    src, version, code = SOURCES[mode]
    return dict(run=run, mode=mode, flavor=flavor, source=src, version=version, code=code,
                profile='inert-no-signing')


def open_leaf(path):
    """Only beneath a trusted, host-created directory; no nested untrusted paths."""
    fd = os.open(path, FLAGS)
    try:
        status = os.fstat(fd)
        expect(stat.S_ISREG(status.st_mode) and status.st_nlink == 1, 'not a single regular file')
        expect(0 < status.st_size <= LIMIT, 'payload size outside allowed range')
        return os.fdopen(fd, 'rb')
    except BaseException:
        os.close(fd)
        raise


def digest(handle, sink=None):
    sha = hashlib.sha256()
    length = 0
    while chunk := handle.read(1024 * 1024):
        length += len(chunk)
        expect(length <= LIMIT, 'oversize payload')
        sha.update(chunk)
        if sink is not None:
            sink.write(chunk)
    expect(length > 0, 'empty payload')
    return dict(sha256=sha.hexdigest(), bytes=length)


def stage(inbox, handoff, run, mode, flavor):
    # Only the trusted host controller calls this, after sandbox exit and checks.
    row = expected(run, mode, flavor)
    name = f'{mode}-{flavor}'
    expect(not (handoff / f'{name}.json').exists(), 'case already staged')
    with open_leaf(inbox / 'candidate.bin') as src, (handoff / f'{name}.bin').open('xb') as dst:
        row.update(digest(src, dst))
    with (handoff / f'{name}.json').open('x', encoding='ascii') as stream:
        json.dump(row, stream, sort_keys=True)


def gate(handoff, run):
    allowed = {f'{mode}-{flavor}.{ext}' for mode, flavor in MATRIX for ext in ('bin', 'json')}
    expect({x.name for x in handoff.iterdir()} == allowed, 'missing, duplicate or unexpected candidate files')
    rows = []
    for mode, flavor in MATRIX:
        name = f'{mode}-{flavor}'
        with open_leaf(handoff / f'{name}.json') as ctl:
            receipt = ctl.read(2049)
        expect(len(receipt) <= 2048, 'oversize receipt')
        row = expected(run, mode, flavor)
        with open_leaf(handoff / f'{name}.bin') as data:
            row.update(digest(data))
        expect(json.dumps(row, sort_keys=True).encode('ascii') == receipt,
               f'case identity or payload hash mismatch: {name}')
        rows.append(row)
    expect(len({r['sha256'] for r in rows}) == len(MATRIX), 'reused payload across cases')
    return rows


def main():
    cli = argparse.ArgumentParser()
    cli.add_argument('action', choices=('stage', 'gate'))
    cli.add_argument('--handoff', type=Path, required=True)
    cli.add_argument('--run', required=True)
    cli.add_argument('--inbox', type=Path)
    cli.add_argument('--mode')
    cli.add_argument('--flavor')
    args = cli.parse_args()
    if args.action == 'stage':
        stage(args.inbox, args.handoff, args.run, args.mode, args.flavor)
    else:
        # Report only the count; never serialize candidate data to CI logs/outputs.
        print(f'PASS: {len(gate(args.handoff, args.run))} run-bound isolated inert candidates')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError) as exc:
        raise SystemExit(f'Private gate refused: {exc}') from None
