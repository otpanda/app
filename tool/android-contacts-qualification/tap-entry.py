#!/usr/bin/env python3
"""Reads a uiautomator dump XML and prints "x y <resource-id>" for the system permission-dialog button
to tap. Matches ONLY clickable nodes inside the permission controller (package
com.android.permissioncontroller): first by exact resource-id (comma list, in order), then clickable
Button nodes whose text exactly equals a fallback text (comma list, in order). The dialog title and
other text-only nodes never match. Exit 1 when no button matches.
Usage: tap-entry.py dump.xml <res-id>[,<res-id>...] [text[,text...]]"""
import re, sys
import xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
ids = [x for x in sys.argv[2].split(',') if x]
texts = [x.lower() for x in sys.argv[3].split(',') if x] if len(sys.argv) > 3 else []
def center(n):
    m = re.match(r'\[(\d+),(\d+)\]\[(\d+),(\d+)\]', n.get('bounds', ''))
    if not m: return None
    a, b, c, d = map(int, m.groups())
    if c <= a or d <= b: return None
    return (a + c) // 2, (b + d) // 2
pc = [n for n in root.iter('node')
      if n.get('package', '').startswith('com.android.permissioncontroller') and n.get('clickable') == 'true']
for rid in ids:
    for n in pc:
        if n.get('resource-id', '') == rid:
            c = center(n)
            if c: print(c[0], c[1], rid); sys.exit(0)
for t in texts:
    for n in pc:
        if n.get('class', '').endswith('Button') and n.get('text', '').strip().lower() == t:
            c = center(n)
            if c: print(c[0], c[1], n.get('resource-id', '') or 'button-text:' + t); sys.exit(0)
sys.exit(1)
