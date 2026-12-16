#!/usr/bin/env python3
"""Resolve a manual diagnostic request against the trusted control checkout."""
import argparse
import json
from pathlib import Path
import re
import sys


def require(condition, message):
    if not condition:
        raise ValueError(message)


def decide(policy, repo, event, ref, sha, suffix, flavor):
    require(repo == 'otpanda/app' and event == 'workflow_dispatch'
            and ref == 'refs/heads/main', 'untrusted control context')
    require(re.fullmatch('[0-9a-f]{40}', sha), 'source must be a full immutable commit')
    require(re.fullmatch('[1-9][0-9]?', suffix), 'suffix must be 1 through 99')
    require(flavor in ('google', 'fdroid'), 'invalid flavor')
    require(set(policy) == {'schema', 'approved'} and policy['schema'] == 1
            and isinstance(policy['approved'], list), 'invalid policy')
    allocations = set()
    codes = set()
    labels = set()
    selected = None
    for entry in policy['approved']:
        require(set(entry) == {'commit', 'normal_name', 'normal_code',
                               'following_normal_code', 'suffix'}, 'invalid policy record')
        commit, name, base, following, slot = (entry[k] for k in
            ('commit', 'normal_name', 'normal_code', 'following_normal_code', 'suffix'))
        require(isinstance(commit, str) and re.fullmatch('[0-9a-f]{40}', commit), 'invalid policy commit')
        require(isinstance(name, str) and re.fullmatch(r'1\.0\.0a[1-9][0-9]*\.[1-9][0-9]*', name), 'invalid normal label')
        require(all(type(v) is int for v in (base, following, slot)), 'invalid numeric policy')
        code = base + slot
        require(1 <= slot <= 99 and 0 < base < code < following <= 2100000000, 'no permitted version gap')
        diagnostic = f'{name}.{slot}'
        require((commit, slot) not in allocations and code not in codes and diagnostic not in labels,
                'duplicate diagnostic allocation')
        allocations.add((commit, slot))
        codes.add(code)
        labels.add(diagnostic)
        if commit == sha and slot == int(suffix):
            selected = {'sha': commit, 'name': diagnostic, 'code': code, 'flavor': flavor}
    require(selected is not None, 'commit and version slot not approved')
    return selected


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--policy', type=Path, required=True)
    for field in ('repo', 'event', 'ref', 'sha', 'suffix', 'flavor'):
        parser.add_argument(f'--{field}', required=True)
    args = vars(parser.parse_args())
    source = args.pop('policy')
    try:
        selected = decide(json.loads(source.read_text()), **args)
    except (OSError, ValueError, TypeError, KeyError):
        print('Refused by diagnostic signing policy.', file=sys.stderr)
        return 1
    for key, value in selected.items():
        print(f'{key}={value}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
