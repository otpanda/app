#!/usr/bin/env python3
"""Fail-closed verifier for the sign-out choice journal emulator log. Usage: verify-journal-log.py LOG EXPECTED_API | --phases.
Same rules as verify-staged-log.py: exactly one END marker per ordinary phase with matching ok count and a minimum, kill phases show exactly one KILLING line for their label and nothing else."""
import re, sys
POINTS = ["prepare.after", "wal.after", "stage.after", "journal.afterTemp_1", "journal.afterMove_1", "journal.afterTemp_2", "journal.afterMove_2", "journal.afterTemp_3", "journal.afterMove_3"]
CASES = [("DISCARD", p) for p in POINTS] + [("KEEP", p) for p in ("prepare.after", "wal.after", "stage.after", "journal.afterMove_2", "journal.afterMove_3")]
SEQ = [("run", "sj-env")]
for c, p in CASES: SEQ += [("run", "sj-fresh"), ("kill", f"sj-kill-{c}-{p}"), ("run", f"sj-after-{c}-{p}")]
SEQ += [("run", "sj-q1"), ("run", "sj-q2"), ("run", "sj-q3"), ("run", "sj-cleanup")]
def after_min(c, p):
    if p == "journal.afterTemp_1": return 4
    committed = p == "journal.afterMove_3"  # the journal already said COMMITTED when the process died
    return 6 + 2 + (0 if committed else 1) + (1 if (c == "DISCARD" and not committed) else 0)
MIN_OKS = {"sj-env": 1, "sj-fresh": 2, "sj-q1": 1, "sj-q2": 3, "sj-q3": 7, "sj-cleanup": 2}
for c, p in CASES: MIN_OKS[f"sj-after-{c}-{p}"] = after_min(c, p)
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
            label = name.removeprefix("sj-kill-")
            kills = re.findall(rf"^FIXTURE api={api} KILLING (\S+)\s*$", body, flags=re.M)
            lines = [l for l in body.splitlines() if l.strip()]
            if kills != [label]: errs.append(f"{name}: expected exactly one KILLING {label}, got {kills}")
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
        if name == "sj-env" and not re.search(r"env fingerprint=\S", body): errs.append("sj-env: no fingerprint")
    return errs
if __name__ == "__main__":
    if sys.argv[1] == "--phases": print(" ".join(f"{k}:{n}" for k, n in SEQ)); sys.exit(0)
    errs = verify(open(sys.argv[1], errors="replace").read(), sys.argv[2])
    for e in errs: print("VERIFY FAIL:", e, file=sys.stderr)
    print("VERIFY PASS" if not errs else f"VERIFY FAIL ({len(errs)})")
    sys.exit(1 if errs else 0)
