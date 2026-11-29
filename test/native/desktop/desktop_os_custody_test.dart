import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/desktop/desktop_custody_factory.dart';
import 'package:otpanda_client/native/desktop/software_key_backend.dart';
import 'package:otpanda_client/native/desktop_platform.dart';

/// Real-OS qualification. Runs the host OS's actual key facility through the
/// custody layer. Needs OTPANDA_REAL_OS_CUSTODY=1 (set by the desktop CI job);
/// skipped otherwise. A pass proves that facility works on THIS machine and
/// prints the tier the OS reported. It says nothing about other machines.
void main() {
  noBusTest();
  final on = Platform.environment['OTPANDA_REAL_OS_CUSTODY'] == '1';
  final os = Platform.isLinux
      ? DesktopOs.linux
      : Platform.isWindows
      ? DesktopOs.windows
      : DesktopOs.macos;

  test(
    'host OS key facility: full phone custody flow',
    () async {
      final parent = Directory.systemTemp.createTempSync("osc");
      final dir = parent;
      addTearDown(() => dir.deleteSync(recursive: true));
      final a = await openDesktopCustody(os, dir);
      // ignore: avoid_print
      print('SELFTEST ${a.tested} reason=${a.reason}');
      expect(a.reason, isNull);
      final c = a.custody!;
      final old = await c.keystore.ensureKey();
      final pub = await c.phoneKey.beginNewKey();
      await c.phoneCustody.write('record-for-ci');
      expect(await c.phoneCustody.read(), 'record-for-ci');
      final m = Uint8List.fromList([4, 5, 6]);
      expect(
        verifyDer(pub, m, await c.phoneKey.signDer(m, pending: true)),
        isTrue,
      );
      await c.adoptPhone('ciDevice00001', pub);
      expect(await c.keystore.ensureKey(), pub);
      expect(old, isNot(pub));
      expect(await c.phoneCustody.read(), isNull);
      final p = await c.protection();
      // ignore: avoid_print
      print('PROTECTION ${p.tier.name} ${p.facility}');
      // A second open reuses the pinned backend and same identity.
      final b = await openDesktopCustody(os, dir);
      expect(await b.custody!.keystore.ensureKey(), pub);
      expect(await b.custody!.store.readDeviceId(), 'ciDevice00001');
      await c.keystore.deleteKey();
    },
    skip: on ? null : 'needs OTPANDA_REAL_OS_CUSTODY=1',
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

void noBusTest() {
  test(
    'Linux without a session bus: custody unavailable, nothing created',
    () async {
      final dir = Directory.systemTemp.createTempSync('nobus');
      addTearDown(() => dir.deleteSync(recursive: true));
      final a = await openDesktopCustody(DesktopOs.linux, dir);
      expect(a.custody, isNull);
      expect(
        a.reason,
        startsWith(
          'self_test_failed: secret-service-p256: keyring_unavailable',
        ),
      );
    },
    skip:
        Platform.isLinux &&
            Platform.environment['DBUS_SESSION_BUS_ADDRESS'] == null
        ? null
        : 'needs Linux without a session bus',
  );
}
