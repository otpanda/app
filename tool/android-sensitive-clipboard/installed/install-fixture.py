#!/usr/bin/env python3
"""Idempotent. Copies the debug-only clipboard fixture activity into the generated
android/app/src/debug source set and declares it in the DEBUG manifest only. Never touches
main, release, MainActivity or SensitiveClipboardHost. Run from the repo root after tool/bootstrap.sh."""
import re, shutil, sys
from pathlib import Path
here = Path(__file__).resolve().parent
dbg = Path('android/app/src/debug')
m = dbg / 'AndroidManifest.xml'
if not m.exists():
    sys.exit('HARNESS FAIL: run tool/bootstrap.sh first (no debug manifest)')
dst = dbg / 'kotlin' / 'app' / 'otpanda' / 'fixture'
dst.mkdir(parents=True, exist_ok=True)
for f in (here / 'debug').glob('*.kt'):
    shutil.copyfile(f, dst / f.name)
t = m.read_text()
if 'ClipboardFixtureActivity' not in t:
    body = '''        <activity android:name="app.otpanda.fixture.ClipboardFixtureActivity" android:exported="true" android:launchMode="singleTop"
            android:theme="@style/NormalTheme" android:configChanges="orientation|keyboardHidden|keyboard|screenSize|smallestScreenSize|locale|layoutDirection|fontScale|screenLayout|density|uiMode"
            android:hardwareAccelerated="true" android:windowSoftInputMode="adjustResize"/>
'''
    if '</application>' in t:
        t = t.replace('</application>', body + '    </application>', 1)
    elif '<application' in t:
        t = re.sub(r'<application([^>]*?)\s*/>', lambda mo: '<application' + mo.group(1) + '>\n' + body + '    </application>', t, count=1)
    else:
        t = t.replace('</manifest>', '    <application>\n' + body + '    </application>\n</manifest>', 1)
m.write_text(t)
print('installed clipboard fixture into', dbg)
