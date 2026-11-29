#!/usr/bin/env python3
"""Source guard (not OS evidence): the export fixture is debug/tool only, never in lib or production hosts, and the fake pieces cannot reach a release build."""
from pathlib import Path
r = Path(__file__).resolve().parent.parent.parent
fx = (r / 'tool/android-export-lifecycle/export_fixture_main.dart').read_text()
for need in ("MethodChannel('lockfx/driver')", 'ExportCodesPage(', 'AndroidPasskeySource().get(', 'implements ExportEntrySource'):
    assert need in fx, need
for bad in ('http', 'HttpClient', 'SecureStorage', 'KeyStore', 'File('):
    assert bad not in fx.replace('https://', ''), bad
for p in list((r / 'lib').rglob('*.dart')) + list((r / 'tool/android-native').rglob('*.kt')):
    t = p.read_text()
    for bad in ('export_fixture_main', 'android-export-lifecycle', "mode == \"export\"", 'configureExport', 'dart_save_called'):
        assert bad not in t, (p, bad)
host = (r / 'tool/android-lock-prompt/debug/LockPromptHostActivity.kt').read_text()
assert host.count('configureExport') == 2 and 'private fun configureExport(e: FlutterEngine)' in host
assert (r / 'lib/main.dart').read_text().count('export_fixture_main') == 0
print('PASS export lifecycle fixture source guard (not OS evidence)')
