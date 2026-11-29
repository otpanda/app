#!/usr/bin/env python3
"""Find the OS BiometricPrompt's own cancel control in a uiautomator dump: the clickable full-screen scrim with content-desc 'Tap to cancel authentication'.
Prints 'x y' of a point on the scrim OUTSIDE the credential content (below its lowest non-full-height node), exit 0. Exit 1 if the scrim node or a safe point is missing
(never guesses coordinates). Usage: tap-cancel.py ui.xml"""
import re, sys
xml = open(sys.argv[1], errors='replace').read()
nodes = []
for m in re.finditer(r'<node [^>]*>', xml):
    n = m.group(0)
    g = lambda k: (re.search(k + r'="([^"]*)"', n) or [0, ''])[1]
    b = re.match(r'\[(\d+),(\d+)\]\[(\d+),(\d+)\]', g('bounds'))
    if b: nodes.append((g('package'), g('resource-id'), g('content-desc'), g('clickable') == 'true', tuple(map(int, b.groups()))))
scrim = [x for x in nodes if x[0] == 'com.android.systemui' and x[2] == 'Tap to cancel authentication' and x[3]]
if not scrim: sys.exit(1)
sx0, sy0, sx1, sy1 = scrim[0][4]
inner = [x[4][3] for x in nodes if x[0] == 'com.android.systemui' and x[4][3] < sy1 and x[4][2] - x[4][0] > 100]
bottom = max(inner) if inner else 0
y = (bottom + sy1) // 2
if sy1 - bottom < 120: sys.exit(1)
print((sx0 + sx1) // 2, y)
