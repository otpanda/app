#!/usr/bin/env python3
"""Verify actual instrument output only. This does not create installed proof."""
import re, sys
PHASES = ['ph-provision','ph-restart','ph-denied','ph-faults','ph-path-faults','ph-delete','ph-replay','ph-cleanup']
COUNTS = [3,3,5,5,7,5,5,1]
def verify(text, api):
    errors = []
    if re.search(r'\bFAIL\b|FATAL|INSTRUMENTATION_FAILED|Exception|Process crashed|Segmentation',text,re.I): errors.append('failure marker')
    parts = re.split(r'^== phase (\S+)\s*$', text, flags=re.M)
    if parts[1::2] != PHASES: errors.append('wrong or incomplete phase sequence')
    for name, count, body in zip(PHASES,COUNTS,parts[2::2]):
        ends = re.findall(r'^FIXTURE api=(\d+) END phase=(\S+) oks=(\d+)\s*$',body,re.M)
        if ends != [(str(api),name,str(count))]: errors.append(name+': wrong END')
        if len(re.findall(r'^FIXTURE api='+str(api)+r' ok ',body,re.M)) != count: errors.append(name+': wrong assertion count')
        if not body.strip().endswith('END phase='+name+' oks='+str(count)): errors.append(name+': trailing or missing output')
    return errors
if __name__ == '__main__':
    errs=verify(open(sys.argv[1]).read(),sys.argv[2])
    for e in errs: print('VERIFY FAIL',e)
    print('VERIFY PASS' if not errs else 'VERIFY FAIL')
    sys.exit(bool(errs))
