#!/usr/bin/env python3
"""Fail-closed verifier for the staged-vault crash/reopen log. Usage: verify-staged-log.py LOG EXPECTED_API | --phases (prints kind:name entries for the runner).
Ordinary phases need exactly one END marker with matching ok count. Kill phases must show exactly one KILLING line for their point and nothing else."""
import re, sys
POINTS = ["torn", "stage.afterKey", "stage.afterDoc", "capture.afterDoc", "keep.afterDoc", "discard.afterDeny", "discard.afterKeyDelete", "handoff.afterSink"]
SEQ = [("run", "st-env"), ("run", "st-roundtrip"), ("run", "st-fresh"), ("run", "st-restart")]
for p in POINTS: SEQ += [("run", "st-fresh"), ("kill", "st-kill-" + p), ("run", "st-after-" + p)]
SEQ += [("run", "st-fresh"), ("run", "st-handoff-mismatch"), ("run", "st-cleanup")]
MIN_OKS = {"st-env": 1, "st-roundtrip": 7, "st-fresh": 3, "st-restart": 3, "st-handoff-mismatch": 5, "st-cleanup": 2}
for p in POINTS: MIN_OKS["st-after-" + p] = {"torn": 5, "stage.afterKey": 5, "stage.afterDoc": 5, "capture.afterDoc": 4, "keep.afterDoc": 5, "discard.afterDeny": 6, "discard.afterKeyDelete": 6, "handoff.afterSink": 6}[p]
BAD = re.compile(r"FIXTURE api=\d+ FAIL|FATAL|Aborted|INSTRUMENTATION_FAILED|Traceback|\bsignal \d+|Segmentation|not found|inaccessible|Exception", re.I)
def verify(text, api):
    errs = []
    if not text.strip(): return ["empty log"]
    for n, line in enumerate(text.splitlines(), 1):
        if BAD.search(line): errs.append(f"line {n}: failure marker: {line[:120]}")
    parts = re.split(r"^== phase (\S+)\s*$", text, flags=re.M)
    names, bodies = parts[1::2], parts[2::2]
    if names != [n for _, n in SEQ]: errs.append(f"phase sequence {names} != expected {[n for _, n in SEQ]}")
    for (kind, name), body in zip(SEQ, bodies):
        if kind == "kill":
            point = name.removeprefix("st-kill-")
            kills = re.findall(rf"^FIXTURE api={api} KILLING (\S+)\s*$", body, flags=re.M)
            lines = [l for l in body.splitlines() if l.strip()]
            if kills != [point]: errs.append(f"{name}: expected exactly one KILLING {point}, got {kills}")
            if len(lines) != 1: errs.append(f"{name}: kill phase must contain only the KILLING line, got {len(lines)} lines")
            continue
        ends = re.findall(r"^FIXTURE api=(\d+) END phase=(\S+) oks=(\d+)\s*$", body, flags=re.M)
        if len(ends) != 1: errs.append(f"{name}: expected exactly one END marker, got {len(ends)}"); continue
        a, p, k = ends[0]
        if p != name: errs.append(f"{name}: END marker names phase {p}")
        if a != str(api): errs.append(f"{name}: api {a} != expected {api}")
        if len(re.findall(r"^FIXTURE api=\d+ ok ", body, flags=re.M)) != int(k): errs.append(f"{name}: ok lines != END oks")
        if int(k) < MIN_OKS.get(name, 0): errs.append(f"{name}: oks {k} below minimum {MIN_OKS[name]}")
        if not body.rstrip().splitlines()[-1].startswith(f"FIXTURE api={api} END phase={name} "): errs.append(f"{name}: END marker is not the last line")
        if name == "st-env" and not re.search(r"env fingerprint=\S", body): errs.append("st-env: no fingerprint")
        if name == "st-roundtrip" and not re.search(r"RESULT st-sealer-level=(secure_hardware|software|unknown)\s*$", body, flags=re.M): errs.append("st-roundtrip: missing level RESULT")
    return errs
if __name__ == "__main__":
    if sys.argv[1] == "--phases": print(" ".join(f"{k}:{n}" for k, n in SEQ)); sys.exit(0)
    errs = verify(open(sys.argv[1], errors="replace").read(), sys.argv[2])
    for e in errs: print("VERIFY FAIL:", e, file=sys.stderr)
    print("VERIFY PASS" if not errs else f"VERIFY FAIL ({len(errs)})")
    sys.exit(1 if errs else 0)
