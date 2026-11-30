#!/usr/bin/env python3
"""Fail-closed verifier for the contacts qualification fixture evidence.
Usage: verify-log.py fixture.log EXPECT_API evidence_dir
Exit 0 only when every scenario produced its asserted evidence.
SCOPE: the real ContactSuggestionsHost as composed in the real MainActivity (registration + permission-result
forward), driven through the real engine channel on an emulator, with fixture-seeded contacts: pre-granted
query, system-dialog allow, system-dialog deny, and activity recreation mid-prompt with the permission still
revoked. The recreate case asserts: the surviving prompt is answerable, an early duplicate suggest may answer
empty (platform cancellation), the allow takes effect, and a subsequent query returns the contact. It does NOT
claim the interrupted suggest itself is transparently fulfilled. NOT the Dart share dialog, not a release
build, not hardware, not a real account address book."""
import glob, os, re, sys
LOG = re.compile(r'ev=log name=(\w+)(.*)')
MARK = re.compile(r'ev=mark scenario=(\w+) name=(\w+) value=(\w+)')
def kv(s): return dict(re.findall(r'(\w+)=(\S*)', s))
def parse(path):
    out = {'marks': {}, 'logs': []}
    for line in open(path, errors='replace'):
        m = MARK.search(line)
        if m:
            out['marks'][m.group(2)] = (m.group(1), m.group(3))
            continue
        m = LOG.search(line)
        if m:
            d = kv(m.group(2)); d['name'] = m.group(1)
            out['logs'].append(d)
    return out
def main():
    path, api, outdir = sys.argv[1], sys.argv[2], sys.argv[3]
    lines = open(path, errors='replace').read()
    errs = []
    if f'API={api}' not in lines: errs.append(f'emulator API not {api}')
    ev = parse(path)
    logs, marks = ev['logs'], ev['marks']
    starts = [i for i, d in enumerate(logs) if d['name'] == 'scenario_start']
    def seg(scenario, recreated=None):
        for pos, i in enumerate(starts):
            d = logs[i]
            if d.get('scenario') != scenario: continue
            if recreated is not None and (d.get('recreated') == 'true') != recreated: continue
            end = starts[pos + 1] if pos + 1 < len(starts) else len(logs)
            return i, logs[i:end]
        return None, []
    def has(rows, name, **want):
        return any(d['name'] == name and all(d.get(k) == str(v) for k, v in want.items()) for d in rows)
    def has_email(rows, name):
        return any('dana@example.test' in d.get('emails', '') for d in rows if d['name'] == name)
    # seed_granted: permission already granted (needs_permission=false), query returns the contact.
    i, s = seg('seed_granted')
    if i is None: errs.append('seed_granted: no start')
    else:
        if not has(s, 'needs_permission', value='false'): errs.append('seed_granted: needs_permission != false')
        if not has_email(s, 'suggest_result'): errs.append('seed_granted: no suggest_result containing dana@example.test')
        if not any('Dana_Fixture' in d.get('names','') for d in s if d['name']=='suggest_result'): errs.append('seed_granted: missing contact name from joined display_name (email data4 is empty)')
        if not any(d.get('names') == 'Dana_Fixture,Rami_Fixture' and d.get('emails') == 'dana@example.test,rami@example.test' for d in s if d['name'] == 'name_query_result'): errs.append('seed_granted: name-only query "Fixture" must return Dana then Rami with names')
    # prompt_allow: needs_permission=true, real dialog allow button tapped, query returns the contact.
    i, s = seg('prompt_allow')
    if marks.get('tap_allow', (None, 'no')) != ('prompt_allow', 'yes'): errs.append('prompt_allow: allow button not found/tapped')
    if i is None: errs.append('prompt_allow: no start')
    else:
        if not has(s, 'needs_permission', value='true'): errs.append('prompt_allow: needs_permission != true')
        pr = [j for j, d in enumerate(s) if d['name'] == 'permission_result' and d.get('granted') == 'true']
        if not pr: errs.append('prompt_allow: no native permission_result granted=true')
        elif not any('dana@example.test' in d.get('emails', '') for d in s[pr[-1]:] if d['name'] == 'suggest_result'):
            errs.append('prompt_allow: suggest after the granted result did not return the contact (permission forward broken?)')
    # prompt_deny: needs_permission=true, deny tapped, the future completes EMPTY (no hang).
    i, s = seg('prompt_deny')
    if marks.get('tap_deny', (None, 'no')) != ('prompt_deny', 'yes'): errs.append('prompt_deny: deny button not found/tapped')
    if i is None: errs.append('prompt_deny: no start')
    else:
        if not has(s, 'needs_permission', value='true'): errs.append('prompt_deny: needs_permission != true')
        if not has(s, 'permission_result', granted='false'): errs.append('prompt_deny: no native permission_result granted=false (deny not actually delivered)')
        if not has(s, 'suggest_result', count='0'): errs.append('prompt_deny: no empty suggest_result after deny (hang or wrong answer)')
    # prompt_destroy: activity destroyed mid-prompt (native evidence). The fresh instance, with the
    # permission STILL revoked (needs_permission=true), issues a suggest that may be cancelled empty at
    # once while the ORIGINAL prompt survives (platform duplicate-request cancellation - acceptable,
    # asserted only as answered). The harness allows the surviving prompt: a granted permission_result
    # must arrive, the grant must take effect (needs_permission=false after it) and a subsequent query
    # must return the contact. That subsequent query is the not-wedged proof.
    first_idx, _ = seg('prompt_destroy', recreated=False)
    rec_idx, s = seg('prompt_destroy', recreated=True)
    if first_idx is None: errs.append('prompt_destroy: no initial run')
    if rec_idx is None: errs.append('prompt_destroy: no recreated run')
    if first_idx is not None and rec_idx is not None:
        if not any(first_idx < j < rec_idx and logs[j]['name'] == 'activity_destroy' for j in range(len(logs))):
            errs.append('prompt_destroy: no native activity_destroy between the runs')
    if marks.get('tap_destroy_allow', (None, 'no')) != ('prompt_destroy', 'yes'): errs.append('prompt_destroy: allow button not found/tapped after recreate')
    if rec_idx is not None:
        if not has(s, 'needs_permission', value='true'): errs.append('prompt_destroy: needs_permission != true after recreate (grant arrived before the suggest - destroy path unproven)')
        if not has(s, 'second_result'): errs.append('prompt_destroy: recreated suggest never answered (hung future)')
        pr = [j for j, d in enumerate(s) if d['name'] == 'permission_result' and d.get('granted') == 'true']
        if not pr: errs.append('prompt_destroy: no native permission_result granted=true (forward broken?)')
        else:
            if not any(d['name'] == 'needs_permission' and d.get('value') == 'false' for d in s[pr[-1]:]):
                errs.append('prompt_destroy: grant did not take effect (needs_permission never false after allow)')
            if not any('dana@example.test' in d.get('emails', '') for d in s[pr[-1]:] if d['name'] == 'third_result'):
                errs.append('prompt_destroy: no third_result containing the contact after the grant (wedged?)')
    # Runtime health: FATAL EXCEPTION / Fatal signal in the crash buffer; ANR in / Force finishing in the
    # per-phase full logcat dumps (they are logged in the main/system buffers, not the crash buffer).
    crash = ''
    crash_path = os.path.join(outdir, 'crash.log')
    if os.path.exists(crash_path): crash = open(crash_path, errors='replace').read()
    if re.search(r'FATAL EXCEPTION|Fatal signal', crash): errs.append('fatal crash markers in crash buffer')
    full = ''
    for f in sorted(glob.glob(os.path.join(outdir, 'logcat-*.txt'))):
        full += open(f, errors='replace').read()
    if not full: errs.append('no per-phase full logcat collected')
    elif re.search(r'ANR in|Force finishing', full): errs.append('ANR/force-finish markers in full logcat')
    for e in errs: print('FAIL:', e)
    if errs: sys.exit(1)
    print('PASS: all scenarios evidenced')
main()
