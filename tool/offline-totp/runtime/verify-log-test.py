#!/usr/bin/env python3
"""Negative tests for verify-log.py using synthetic logs. Proves the verifier fails closed; says nothing about a real emulator."""
import importlib.util, os, re, sys
here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("v", os.path.join(here, "verify-log.py")); v = importlib.util.module_from_spec(spec); spec.loader.exec_module(v)
API = 34
def phase(name, oks, extra=()):
    lines = [f"== phase {name}"]
    lines += [f"FIXTURE api={API} {e}" for e in extra]
    lines += [f"FIXTURE api={API} ok check {i}" for i in range(oks)]
    lines.append(f"FIXTURE api={API} END phase={name} oks={oks}")
    return "\n".join(lines)
EXTRA = {"env": ["env fingerprint=generic/x"], "secure-default": ["RESULT secure-default outcome=protection_too_weak"], "size": ["RESULT size65 outcome=accepted"],
         "v2-capability": ["RESULT v2-capability protection=OS_ENCRYPTED reason=null"],
         "v2-provision": [f"RESULT v2-level {a}=software" for a in ("fxsha1", "fxsha256", "fxsha512")],
         "v3-vault": ["RESULT v3-vault-level=software"],
         "v2-keylen": [f"RESULT keylen {n}={'ok' if n <= 64 else 'INVALID_INPUT'}" for n in (10, 20, 32, 64, 65, 100, 128)],
         "seam-provision": [f"RESULT level {a}=software" for a in ("fxsha1", "fxsha256", "fxsha512")]}
EXTRA["fa-length"] = [f"RESULT alias-len {n}=accepted" for n in (64,128,162,200,256,512)] + ["RESULT attributable-form-162=accepted"]
def good(): return {n: phase(n, max(v.MIN_OKS[n], 1) if v.MIN_OKS[n] else 0, EXTRA.get(n, ())) for n in v.PHASES}
def log(d): return "\n".join(d[n] for n in v.PHASES) + "\n"
assert v.verify(log(good()), API) == [], v.verify(log(good()), API)
def expect_fail(name, text, api=API):
    assert v.verify(text, api), f"verifier accepted: {name}"
expect_fail("empty", "")
g = good(); del g["size"]; expect_fail("missing phase", "\n".join(g[n] for n in v.PHASES if n in g))
g = good(); g["seam-loss"] = g["seam-loss"].rsplit("\n", 1)[0]; expect_fail("missing END", log(g))
g = good(); g["seam-loss"] += "\n" + g["seam-loss"].splitlines()[-1]; expect_fail("duplicate END", log(g))
g = good(); g["seam-restart"] = phase("seam-restart", 1); expect_fail("too few oks", log(g))
g = good(); g["cleanup"] = g["cleanup"].replace("oks=1", "oks=0"); expect_fail("ok count mismatch", log(g))
g = good(); g["env"] += f"\nFIXTURE api={API} FAIL something"; expect_fail("FAIL line", log(g))
for marker in ("FATAL EXCEPTION: main", "Aborted", "java.lang.NullPointerException", "Segmentation fault"):
    g = good(); g["size"] = g["size"].replace("RESULT size65", marker + "\nFIXTURE api=34 RESULT size65"); expect_fail(marker, log(g))
g = good(); g["secure-default"] = phase("secure-default", 2); expect_fail("missing secure-default RESULT", log(g))
g = good(); g["size"] = phase("size", 0); expect_fail("missing size65", log(g))
g = good(); g["seam-provision"] = phase("seam-provision", 4, EXTRA["seam-provision"][:2]); expect_fail("missing level marker", log(g))
g = good(); g["seam-provision"] = phase("seam-provision", 4, [x.replace("software", "null") for x in EXTRA["seam-provision"]]); expect_fail("null level", log(g))
expect_fail("wrong api", log(good()), api=30)
g = good(); g["env"] = g["env"] + "\ntrailing noise"; expect_fail("trailing noise", log(g))
g = good(); g["env"] = g["env"].replace("END phase=env", "END phase=cleanup"); expect_fail("wrong END name", log(g))
expect_fail("truncated log", log(good())[:-40])
print("PASS verifier negative tests (synthetic logs; verifier fails closed on empty, missing, duplicate, truncated, crash, wrong API)")
g = good(); g["v2-keylen"] = phase("v2-keylen", 7, EXTRA["v2-keylen"][:5]); expect_fail("missing keylen result", log(g))
g = good(); g["v2-keylen"] = phase("v2-keylen", 7, [x.replace("=INVALID_INPUT", "=WRONG_CODE") for x in EXTRA["v2-keylen"]]); expect_fail("wrong code", log(g))
g = good(); g["v2-capability"] = phase("v2-capability", 2, ["RESULT v2-capability protection=UNAVAILABLE reason=x"]); expect_fail("unavailable capability", log(g))
g = good(); g["v2-provision"] = phase("v2-provision", 5, EXTRA["v2-provision"][:2]); expect_fail("missing v2 level", log(g))
g = good(); del g["v2-pending-retry"]; expect_fail("missing v2 phase", "\n".join(g[n] for n in v.PHASES if n in g))
print("PASS v2 verifier negatives")
g = good(); g["v3-vault"] = phase("v3-vault", 10); expect_fail("missing v3 level", log(g))
g = good(); g["v3-vault"] = phase("v3-vault", 10, ["RESULT v3-vault-level=null"]); expect_fail("null v3 level", log(g))
g = good(); del g["v3-pending-retry"]; expect_fail("missing v3 phase", "\n".join(g[n] for n in v.PHASES if n in g))
g = good(); g["v3-enroll"] = phase("v3-enroll", 2); expect_fail("too few v3 oks", log(g))
print("PASS v3 verifier negatives")

for n in (64,128,162,200,256,512):
    expect_fail("missing alias measurement", log(good()).replace(f"RESULT alias-len {n}=", "RESULT missing="))
expect_fail("missing form measurement", log(good()).replace("RESULT attributable-form-162=", "RESULT missing="))
print("PASS alias measurement negatives")
