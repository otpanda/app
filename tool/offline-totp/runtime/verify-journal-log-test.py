#!/usr/bin/env python3
"""Negative tests for verify-journal-log.py on synthetic logs. Proves the verifier fails closed; says nothing about a real emulator."""
import importlib.util, os
here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("v", os.path.join(here, "verify-journal-log.py")); v = importlib.util.module_from_spec(spec); spec.loader.exec_module(v)
API = 34
def good_parts():
    out = []
    for kind, name in v.SEQ:
        L = [f"== phase {name}"]
        if kind == "kill": L.append(f"FIXTURE api={API} KILLING {name.removeprefix('sj-kill-')}")
        else:
            k = max(v.MIN_OKS.get(name, 0), 1)
            if name == "sj-env": L.append(f"FIXTURE api={API} env fingerprint=generic/x")
            L += [f"FIXTURE api={API} ok c{i}" for i in range(k)] + [f"FIXTURE api={API} END phase={name} oks={k}"]
        out.append("\n".join(L))
    return out
def log(parts): return "\n".join(parts) + "\n"
names = [n for _, n in v.SEQ]
assert v.verify(log(good_parts()), API) == [], "good log must pass"
def expect_fail(parts, why): assert v.verify(log(parts), API), f"verifier accepted: {why}"
p = good_parts(); del p[5]; expect_fail(p, "missing phase")
i = names.index("sj-kill-DISCARD-journal.afterMove_1"); j = names.index("sj-after-DISCARD-journal.afterMove_1")
p = good_parts(); p[i] += f"\nFIXTURE api={API} END phase={names[i]} oks=0"; expect_fail(p, "kill phase that ran on")
p = good_parts(); p[i] = f"== phase {names[i]}"; expect_fail(p, "kill phase with no KILLING line")
p = good_parts(); p[i] = p[i].replace("afterMove_1", "afterMove_2"); expect_fail(p, "kill line for the wrong point")
p = good_parts(); p[j] = p[j].replace("ok c0", "FAIL x"); expect_fail(p, "failed check")
p = good_parts(); p[j] = "\n".join(p[j].splitlines()[:-1]); expect_fail(p, "truncated phase")
p = good_parts(); p[j] = p[j].replace(f"api={API} END", "api=33 END"); expect_fail(p, "wrong api")
p = good_parts(); k = v.MIN_OKS[names[j]]; p[j] = "\n".join(l for l in p[j].splitlines() if not l.endswith(" c0") and "END" not in l) + f"\nFIXTURE api={API} END phase={names[j]} oks={k-1}"; expect_fail(p, "ok count mismatch / below minimum")
p = good_parts(); p[j] += f"\nFIXTURE api={API} note Exception in thread"; expect_fail(p, "exception marker")
assert v.verify("", API) == ["empty log"]
print("PASS journal verifier negatives")
