#!/usr/bin/env python3
"""Idempotent. Copies the debug-only contacts fixture activity into the generated
android/app/src/debug source set and declares it plus the debug-only WRITE_CONTACTS
permission in the DEBUG manifest only. Never touches main, release, MainActivity or
ContactSuggestionsHost. Run from the repo root after tool/bootstrap.sh."""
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
if 'android.permission.WRITE_CONTACTS' not in t:
    # uses-permission is a child of <manifest>: insert right after its opening tag. This does not
    # depend on an <application> element being present in the generated debug manifest.
    t2 = re.sub(r'(<manifest\b[^>]*>)',
                '\\1\n    <uses-permission android:name="android.permission.WRITE_CONTACTS"/>',
                t, count=1)
    if t2 == t:
        sys.exit('HARNESS FAIL: no <manifest> tag in debug manifest')
    t = t2
if 'ContactsFixtureActivity' not in t:
    body = '''        <activity android:name="app.otpanda.fixture.ContactsFixtureActivity" android:exported="true" android:launchMode="singleTop"
            android:theme="@style/NormalTheme" android:configChanges="orientation|keyboardHidden|keyboard|screenSize|smallestScreenSize|locale|layoutDirection|fontScale|screenLayout|density|uiMode"
            android:hardwareAccelerated="true" android:windowSoftInputMode="adjustResize"/>
'''
    if '</application>' in t:
        t = t.replace('</application>', body + '    </application>', 1)
    elif '<application' in t:
        t = re.sub(r'<application([^>]*?)\s*/>', lambda mo: '<application' + mo.group(1) + '>\n' + body + '    </application>', t, count=1)
    else:
        # No <application> element at all: create one so the activity is declared.
        t = t.replace('</manifest>', '    <application>\n' + body + '    </application>\n</manifest>', 1)
m.write_text(t)
print('installed contacts fixture into', dbg)
