#!/usr/bin/env python3
"""Enable the JS sharing bridge in an already-built Pages artifact only."""
from pathlib import Path
import sys
p = Path(sys.argv[1])
s = p.read_text()
needle = '<script src="session-bootstrap.js"></script>'
flag = '<script>globalThis.OTPandaSharingEnabled=true;</script>'
if s.count(needle) != 1 or flag in s:
    raise SystemExit('Unexpected web bootstrap; refusing to patch')
p.write_text(s.replace(needle, flag + needle))
