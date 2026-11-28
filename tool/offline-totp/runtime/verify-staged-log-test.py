#!/usr/bin/env python3
"""Negative tests for verify-staged-log.py on synthetic logs. Proves the verifier fails closed; says nothing about a real emulator."""
import importlib.util, os, sys
here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("v", os.path.join(here, "verify-staged-log.py")); v = importlib.util.module_from_spec(spec); spec.loader.exec_module(v)
API = 34
def good_parts():
    out = []
    for kind, name in v.SEQ:
        L = [f"== phase {name}"]
        if kind == "kill": L.append(f"FIXTURE api={API} KILLING {name.removeprefix('st-kill-')}")
        else:
            k = max(v.MIN_OKS.get(name, 0), 1)
            if name == "st-env": L.append(f"FIXTURE api={API} env fingerprint=generic/x")
            if name == "st-roundtrip": L.append(f"FIXTURE api={API} RESULT st-sealer-level=software")
            L += [f"FIXTURE api={API} ok c{i}" for i in range(k)] + [f"FIXTURE api={API} END phase={name} oks={k}"]
        out.append("\n".join(L))
    return out
def log(parts): return "\n".join(parts) + "\n"
assert v.verify(log(good_parts()), API) == [], "good log must pass"
def expect_fail(parts, why):
    assert v.verify(log(parts), API), f"verifier accepted: {why}"
p = good_parts(); del p[5]; expect_fail(p, "missing kill phase")
p = good_parts(); i = [n for _, n in v.SEQ].index("st-kill-keep.afterDoc"); p[i] += f"\nFIXTURE api={API} END phase=st-kill-keep.afterDoc oks=0"; expect_fail(p, "kill phase that ran on")
p = good_parts(); p[i] = "== phase st-kill-keep.afterDoc"; expect_fail(p, "kill phase with no KILLING line")
p = good_parts(); p[i] = p[i].replace("KILLING keep.afterDoc", "KILLING capture.afterDoc"); expect_fail(p, "kill line for the wrong point")
p = good_parts(); j = [n for _, n in v.SEQ].index("st-after-keep.afterDoc"); p[j] = p[j].replace("ok c0", f"FAIL x"); expect_fail(p, "failed check")
p = good_parts(); p[j] = "\n".join(p[j].splitlines()[:-1]); expect_fail(p, "truncated phase")
p = good_parts(); p[j] = p[j].replace(f"api={API} END", "api=33 END"); expect_fail(p, "wrong api")
p = good_parts(); p[j] = p[j].replace("oks=5", "oks=2"); expect_fail(p, "ok count mismatch")
p = good_parts(); p[j] += "\nFIXTURE api=34 note Exception in thread"; expect_fail(p, "exception marker")
assert v.verify("", API) == ["empty log"]
print("PASS staged verifier negatives")
