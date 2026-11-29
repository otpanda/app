import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/desktop/desktop_custody.dart';
import 'package:otpanda_client/native/desktop/desktop_files.dart';
import 'package:otpanda_client/native/desktop/linux_secret_service.dart';
import 'package:otpanda_client/native/desktop/software_key_backend.dart';
import 'package:otpanda_client/native/native_auth.dart';

/// Runs only against a real, unlocked Secret Service on the session bus:
///   dbus-run-session -- sh -c 'echo x | gnome-keyring-daemon --unlock ...'
/// with OTPANDA_REAL_KEYRING=1. Otherwise it is skipped, never faked.
void main() {
  final real = Platform.environment['OTPANDA_REAL_KEYRING'] == '1';
  final skip = real
      ? null
      : 'needs OTPANDA_REAL_KEYRING=1 and a session keyring';

  test(
    'real Secret Service: round trip, replace, delete, custody flow',
    () async {
      final v = SecretServiceVault(application: 'app.otpanda.desktop.test');
      final data = Uint8List.fromList(List.generate(40, (i) => i * 5 % 256));
      expect(await v.read('t/one'), isNull);
      await v.write('t/one', data);
      expect(await v.read('t/one'), data);
      await v.write('t/one', Uint8List.fromList([1]));
      expect(await v.read('t/one'), Uint8List.fromList([1]));
      await v.delete('t/one');
      await v.delete('t/one');
      expect(await v.read('t/one'), isNull);

      final dir = Directory.systemTemp.createTempSync('lk');
      addTearDown(() => dir.deleteSync(recursive: true));
      DesktopCustody open() => DesktopCustody(
        backend: SecretVaultKeyBackend(
          v,
          'Secret Service',
          backendId: 'secret-service-p256',
        ),
        vault: v,
        state: FileStateCell(dir, 'c.json'),
      );
      final c = open();
      final old = await c.keystore.ensureKey();
      final pub = await c.phoneKey.beginNewKey();
      await c.phoneCustody.write('real-record');
      expect(await open().phoneCustody.read(), 'real-record');
      final m = Uint8List.fromList([7, 7]);
      expect(
        verifyDer(pub, m, await c.phoneKey.signDer(m, pending: true)),
        isTrue,
      );
      await c.adoptPhone('devDevice0001', pub);
      expect(await open().keystore.ensureKey(), pub);
      expect(await open().phoneCustody.read(), isNull);
      expect(old, isNot(pub));
      expect((await c.protection()).tier, DesktopProtectionTier.osEncrypted);
      await c.keystore.deleteKey();
    },
    skip: skip,
  );

  test('no session bus: explicit keyring_unavailable, no fallback', () async {
    final v = SecretServiceVault(connect: () => throw StateError('no bus'));
    try {
      await v.write('x', Uint8List(1));
      fail('should fail');
    } on NativeAuthException catch (e) {
      expect(e.kind, 'keyring_unavailable');
    }
  });
}
