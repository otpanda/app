#!/usr/bin/env python3
"""Apply a test-only overlay in the disposable CI checkout after bootstrap."""
import json
from pathlib import Path
import re
import shutil
import sys
from urllib.parse import unquote, urlparse

asset = Path(sys.argv[1]).resolve(strict=True)
root = Path.cwd()
fixture = root / 'tool/623-witness-fixture'
assert (root / 'android/app/src/main/kotlin/app/otpanda/MainActivity.kt').is_file()

def exact(path, old, new):
    text = path.read_text()
    assert text.count(old) == 1, (path, old)
    path.write_text(text.replace(old, new))

# Pin the real workspace connection to SQLite's READONLY open mode. The test
# target has no other Dart entry point; no production file change is committed.
db = root / 'lib/offline_totp/encrypted_workspace_database.dart'
exact(db, '    final existed = File(path).existsSync();', '''    if (allowCreate) throw StateError('fixture does not create a workspace');
    final existed = File(path).existsSync();''')
exact(db, 'mode: allowCreate ? OpenMode.readWriteCreate : OpenMode.readWrite,', 'mode: OpenMode.readOnly,')
exact(db, '  final Database _db;', '''  final Database _db;
  // Synchronous test-only borrow of the existing owner's exact handle.
  int with623ReadOnlyOwnerHandle(int Function(Pointer<Void>) probe) {
    _ready();
    if (_inTransaction) throw StateError('workspace already in use');
    _inTransaction = true;
    try {
      return probe(_db.handle.cast<Void>());
    } finally {
      _inTransaction = false;
    }
  }''')
exact(db, "import 'dart:convert';", "import 'dart:convert';\nimport 'dart:ffi';")
# Make routine mutation methods unreachable even if a future fixture calls one.
original = db.read_text()
replacement, number = re.subn(
    r'  T transaction<T>\(T Function\(\) action\) \{[\s\S]+?\n  \}',
    '  T transaction<T>(T Function() action) =>\n      throw StateError(\'fixture has no write route\');'.replace('=>\n','=>\\n'),
    original,
)
assert number == 1
db.write_text(replacement)

shutil.copyfile(fixture / 'witness.dart', root / 'lib/witness623_fixture.dart')
shutil.copyfile(fixture / 'MainActivity.kt', root / 'android/app/src/main/kotlin/app/otpanda/MainActivity.kt')
gradle = root / 'android/app/build.gradle.kts'
text = gradle.read_text()
text, count = re.subn(r'applicationId\s*=\s*"app\.otpanda"', 'applicationId = "app.otpanda.witness623"', text)
assert count == 1
assert text.count('    defaultConfig {') == 1
text = text.replace('    defaultConfig {', '    packaging { jniLibs { useLegacyPackaging = false } }\n    defaultConfig {')
gradle.write_text(text)
manifest = root / 'android/app/src/main/AndroidManifest.xml'
exact(manifest, 'android:name=".MainActivity"', 'android:name="app.otpanda.MainActivity"')
# Keep the standard Gradle debug manifest for the Dart VM service. No test path
# calls the API or supplies an account, and only the test activity is registered.

package_config = root / '.dart_tool/package_config.json'
resolved = next(item for item in json.loads(package_config.read_text())['packages'] if item['name'] == 'sqlite3')
uri = urlparse(resolved['rootUri'])
assert uri.scheme in ('', 'file')
pkg = Path(unquote(uri.path))
if not pkg.is_absolute():
    pkg = package_config.parent / pkg
pkg = pkg.resolve(strict=True)
assert pkg.name == 'sqlite3-3.9.2'
copy = root / '.dart_tool/otp623-sqlite3'
shutil.copytree(pkg, copy, dirs_exist_ok=True)
(copy / 'pubspec.yaml').write_text((copy / 'pubspec.yaml').read_text().replace('resolution: workspace\n', ''))
(root / 'pubspec_overrides.yaml').write_text('dependency_overrides:\n  sqlite3:\n    path: .dart_tool/otp623-sqlite3\n')
hook = copy / 'hook/build.dart'
marker = '    final sqlite = SqliteBinary.forBuild(input);'
exact(hook, marker, '''    if (input.config.code.targetOS == OS.android) {
      if (input.config.code.targetArchitecture != Architecture.x64) {
        throw StateError('only the qualified x86_64 fixture target is allowed');
      }
      final pinned = File(%s);
      if (!pinned.existsSync()) throw StateError('missing audited test ELF');
      output.dependencies.add(pinned.uri);
      output.assets.code.add(CodeAsset(
        package: package,
        name: name,
        linkMode: DynamicLoadingBundled(),
        file: pinned.uri,
      ));
      return;
    }
''' % json.dumps(str(asset)) + marker)
