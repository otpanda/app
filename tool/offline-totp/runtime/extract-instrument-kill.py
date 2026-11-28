#!/usr/bin/env python3
"""For a phase that is EXPECTED to end its own process (SIGKILL). Keeps only FIXTURE lines. A normal instrumentation completion (code -1) means the kill did not happen: FAIL.
Usage: extract-instrument-kill.py PHASE API < raw"""
import re, sys
def extract(raw, api):
    out, done = [], False
    for line in raw.replace("\r", "").splitlines():
        line = re.sub(r"^INSTRUMENTATION_STATUS: stream=", "", line)
        if re.match(r"INSTRUMENTATION_CODE: -1$", line): done = True
        if line.startswith("FIXTURE "): out.append(line)
    if done: out.append(f"FIXTURE api={api} FAIL instrumentation completed normally; the process was not killed")
    return out
if __name__ == "__main__":
    print("\n".join(extract(sys.stdin.read(), sys.argv[2])))
