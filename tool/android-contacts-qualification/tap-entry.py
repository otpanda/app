#!/usr/bin/env python3
"""Reads a uiautomator dump XML and prints "x y <resource-id>" for the system permission-dialog button
to tap. Matches ONLY clickable nodes inside a permission controller package (package containing
"permissioncontroller", covering both com.android.permissioncontroller and the Google-mainline
com.google.android.permissioncontroller): first by exact button id (the part after ":id/", which keeps
its name on both packages), then clickable Button nodes whose text exactly equals a fallback text
(comma list, in order). The dialog title and other text-only nodes never match. Exit 1 when no button
matches. Usage: tap-entry.py dump.xml <res-id>[,<res-id>...] [text[,text...]]"""
import re, sys
import xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
ids = [x.split(':id/')[-1] for x in sys.argv[2].split(',') if x]
texts = [x.lower() for x in sys.argv[3].split(',') if x] if len(sys.argv) > 3 else []
pkgf = sys.argv[4] if len(sys.argv) > 4 else 'permissioncontroller'
def center(n):
    m = re.match(r'\[(\d+),(\d+)\]\[(\d+),(\d+)\]', n.get('bounds', ''))
    if not m: return None
    a, b, c, d = map(int, m.groups())
    if c <= a or d <= b: return None
    return (a + c) // 2, (b + d) // 2
def idpart(n):
    rid = n.get('resource-id', '')
    return rid.split(':id/', 1)[1] if ':id/' in rid else ''
pc = [n for n in root.iter('node')
      if pkgf in n.get('package', '') and n.get('clickable') == 'true']
for rid in ids:
    for n in pc:
        if idpart(n) == rid:
            c = center(n)
            if c: print(c[0], c[1], n.get('resource-id', '')); sys.exit(0)
for t in texts:
    for n in pc:
        if n.get('class', '').endswith('Button') and n.get('text', '').strip().lower() == t:
            c = center(n)
            if c: print(c[0], c[1], n.get('resource-id', '') or 'button-text:' + t); sys.exit(0)
sys.exit(1)
