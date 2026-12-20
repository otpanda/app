import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/import_recovery_journal.dart';
import 'package:otpanda_client/native/desktop/desktop_custody.dart';
import 'package:otpanda_client/native/desktop/desktop_files.dart';
import 'package:otpanda_client/native/desktop/desktop_native_auth.dart';
import 'package:otpanda_client/native/desktop/desktop_platform_impl.dart';
import 'package:otpanda_client/native/desktop/software_key_backend.dart';
import 'package:otpanda_client/native/desktop_platform.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_signing.dart';

class MemVault implements DesktopSecretVault {
  final m = <String, Uint8List>{};
  @override
  Future<Uint8List?> read(String n) async => m[n];
  @override
  Future<void> write(String n, Uint8List v) async =>
      m[n] = Uint8List.fromList(v);
  @override
  Future<void> delete(String n) async => m.remove(n);
}

Uint8List _b64(String s) =>
    Uint8List.fromList(base64Url.decode(base64Url.normalize(s)));

/// SYNTHETIC API stand-in. It verifies the signature the client sent against
/// the desktop message only (the server's own rule), so a wrong domain or
/// endpoint fails here exactly as it would at the real API.
class FakeApi {
  FakeApi(this.pub, this.device);
  final Uint8List pub;
  final String device;
  final calls = <String>[];
  final bodies = <Map<String, dynamic>>[];
  final nonces = <String>[];
  int n = 0;
  List<int> renewStatuses = [200];
  int logoutStatus = 204;
  bool lastVerified = false;

  Future<({int status, Map<String, dynamic>? body})> post(
    String path,
    Map<String, dynamic> body,
  ) async {
    calls.add(path);
    bodies.add(body);
    if (path == '/auth/desktop/challenge') {
      final nonce = 'nonce-${++n}';
      nonces.add(nonce);
      return (
        status: 200,
        body: {
          'device_id': body['device_id'],
          'nonce': nonce,
          'expires_at': 1900000000000 + n,
        },
      );
    }
    final purpose = path == '/auth/desktop/renew'
        ? NativePurpose.renew
        : NativePurpose.logout;
    lastVerified = verifyDer(
      pub,
      desktopMessage(
        purpose: purpose,
        deviceId: body['device_id'] as String,
        nonce: body['nonce'] as String,
        expiresAt: body['expires_at'] as int,
      ),
      derFromRaw(_b64(body['signature'] as String)),
    );
    if (purpose == NativePurpose.logout) {
      return (status: lastVerified ? logoutStatus : 401, body: null);
    }
    final st = renewStatuses.isEmpty ? 401 : renewStatuses.removeAt(0);
    if (!lastVerified) return (status: 401, body: {'error': 'invalid_grant'});
    return st == 200
        ? (
            status: 200,
            body: {'access': 'acc-$n', 'access_expires_at': 1900000900000},
          )
        : (status: st, body: {'error': 'invalid_grant'});
  }
}

Future<void> expectKind(Future<Object?> f, String kind) async {
  try {
    await f;
    fail('expected $kind');
  } on NativeAuthException catch (e) {
    expect(e.kind, kind);
  }
}

void main() {
  late Directory dir;
  late MemVault vault;
  late DesktopCustody custody;
  late Uint8List pub;
  late FakeApi api;
  late DesktopNativeAuth auth;
  Completer<void>? heldRenewal, enteredRenewal;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('dna');
    vault = MemVault();
    custody = DesktopCustody(
      backend: SecretVaultKeyBackend(vault, 'memory (synthetic)'),
      vault: vault,
      state: FileStateCell(dir, 'custody.json'),
    );
    pub = await custody.keystore.ensureKey();
    await custody.store.writeDeviceId('desktopDevice01');
    api = FakeApi(pub, 'desktopDevice01');
    heldRenewal = enteredRenewal = null;
    auth = DesktopNativeAuth(
      post: (path, body) async {
        final reply = await api.post(path, body);
        if (path == '/auth/desktop/renew' && heldRenewal != null) {
          final held = heldRenewal!;
          heldRenewal = null;
          enteredRenewal!.complete();
          await held.future;
        }
        return reply;
      },
      keystore: custody.keystore,
      store: custody.store,
      apiOrigin: 'https://api.example.test',
    );
  });
  tearDown(() => dir.delete(recursive: true));

  for (final status in [200, 503]) {
    test(
      'desktop logout retires old renewal $status without stalling its successor',
      () async {
        api.renewStatuses = [status];
        final entered = enteredRenewal = Completer<void>();
        final held = heldRenewal = Completer<void>();
        final old = auth.renew();
        final rejectsOld = expectKind(old, 'superseded');
        await entered.future;
        await auth.logout();
        expect(await custody.store.readDeviceId(), isNull);
        expect(await auth.renew(), isNull);
        // A newly admitted desktop registration can renew before the held reply
        // arrives. It must not join the old single-flight or adopt its result.
        final successor = await custody.keystore.ensureKey();
        await custody.store.writeDeviceId('desktopDevice01');
        api = FakeApi(successor, 'desktopDevice01');
        expect(
          await auth.renew().timeout(const Duration(seconds: 2)),
          isNotNull,
        );
        held.complete();
        await rejectsOld;
        expect(await custody.store.readDeviceId(), 'desktopDevice01');
        expect(api.calls, ['/auth/desktop/challenge', '/auth/desktop/renew']);
      },
    );
  }

  test('message is the five desktop lines, not the Android message', () {
    final m = utf8.decode(
      desktopMessage(
        purpose: NativePurpose.renew,
        deviceId: 'D',
        nonce: 'N',
        expiresAt: 5,
      ),
    );
    expect(m, 'otpanda-desktop-v1\nPOST /auth/desktop/renew\nD\nN\n5');
    expect(
      utf8.decode(
        desktopMessage(
          purpose: NativePurpose.logout,
          deviceId: 'D',
          nonce: 'N',
          expiresAt: 5,
        ),
      ),
      'otpanda-desktop-v1\nPOST /auth/desktop/logout\nD\nN\n5',
    );
    expect(
      m,
      isNot(
        utf8.decode(
          nativeMessage(
            purpose: NativePurpose.renew,
            deviceId: 'D',
            nonce: 'N',
            expiresAt: 5,
          ),
        ),
      ),
    );
  });

  test(
    'renew signs the desktop message and uses only desktop routes',
    () async {
      final s = await auth.renew();
      expect(s?.deviceId, 'desktopDevice01');
      expect(s?.access, startsWith('acc-'));
      expect(api.calls, ['/auth/desktop/challenge', '/auth/desktop/renew']);
      expect(api.lastVerified, isTrue);
      final vec = Platform.environment['DESKTOP_AUTH_VECTOR'];
      if (vec != null) {
        // Out-of-band: lets a Node check verify this exact signature with the
        // API's own message builder. Synthetic key, written only when asked.
        File(vec).writeAsStringSync(
          jsonEncode({
            'pub': base64.encode(pub),
            'device_id': 'desktopDevice01',
            'nonce': api.nonces.last,
            'expires_at': api.bodies.last['expires_at'],
            'signature': api.bodies.last['signature'],
          }),
        );
      }
      expect(api.bodies.last.keys.toSet(), {
        'device_id',
        'nonce',
        'expires_at',
        'signature',
      });
      expect(api.bodies.first, {
        'device_id': 'desktopDevice01',
        'purpose': 'renew',
      });
    },
  );

  test(
    'a signature over the Android domain is rejected by the desktop rule',
    () async {
      final msg = nativeMessage(
        purpose: NativePurpose.renew,
        deviceId: 'desktopDevice01',
        nonce: 'x',
        expiresAt: 1,
      );
      final der = await custody.keystore.signDer(msg);
      expect(
        verifyDer(
          pub,
          desktopMessage(
            purpose: NativePurpose.renew,
            deviceId: 'desktopDevice01',
            nonce: 'x',
            expiresAt: 1,
          ),
          der,
        ),
        isFalse,
      );
    },
  );

  test('401 is retried once with a fresh challenge; then invalid_grant and '
      'nothing local is deleted', () async {
    api.renewStatuses = [401, 200];
    expect((await auth.renew())?.access, isNotNull);
    expect(api.nonces.length, 2);
    expect(
      api.bodies
          .where((b) => b.containsKey('signature'))
          .map((b) => b['nonce'])
          .toSet()
          .length,
      2,
    );

    api.calls.clear();
    api.renewStatuses = [401, 401];
    await expectKind(auth.renew(), 'invalid_grant');
    expect(api.calls.where((c) => c == '/auth/desktop/renew').length, 2);
    expect(await custody.store.readDeviceId(), 'desktopDevice01');
    expect(await custody.keystore.ensureKey(), pub);
  });

  test('429, 503, malformed 200 and a thrown transport map to kinds', () async {
    api.renewStatuses = [429];
    await expectKind(auth.renew(), 'rate_limited');
    api.renewStatuses = [503];
    await expectKind(auth.renew(), 'unavailable');
    final bad = DesktopNativeAuth(
      post: (p, b) async => p.endsWith('challenge')
          ? (
              status: 200,
              body: {
                'device_id': b['device_id'],
                'nonce': 'n',
                'expires_at': 1,
              },
            )
          : (status: 200, body: {'access': 1}),
      keystore: custody.keystore,
      store: custody.store,
      apiOrigin: 'https://api.example.test',
    );
    await expectKind(bad.renew(), 'protocol');
    final down = DesktopNativeAuth(
      post: (p, b) async => throw const SocketException('x'),
      keystore: custody.keystore,
      store: custody.store,
      apiOrigin: 'https://api.example.test',
    );
    await expectKind(down.renew(), 'network');
    expect(await custody.store.readDeviceId(), 'desktopDevice01');
  });

  test(
    'parallel renew shares one request; signed out is null with no I/O',
    () async {
      final a = auth.renew(), b = auth.renew();
      await Future.wait([a, b]);
      expect(api.calls.where((c) => c.endsWith('renew')).length, 1);
      await custody.store.clear();
      api.calls.clear();
      expect(await auth.renew(), isNull);
      await auth.logout();
      expect(api.calls, isEmpty);
    },
  );

  test('logout clears local material only after a 204', () async {
    api.logoutStatus = 500;
    await expectKind(auth.logout(), 'protocol');
    expect(await custody.store.readDeviceId(), 'desktopDevice01');
    expect(await custody.keystore.ensureKey(), pub);
    api.logoutStatus = 401;
    await expectKind(auth.logout(), 'invalid_grant');
    expect(await custody.store.readDeviceId(), 'desktopDevice01');
    api.logoutStatus = 204;
    await auth.logout();
    expect(api.calls.last, '/auth/desktop/logout');
    expect(api.lastVerified, isTrue);
    expect(await custody.store.readDeviceId(), isNull);
    expect(vault.m.keys.where((k) => k.startsWith('key/')), isEmpty);
  });

  test('typed logout recognizes only a desktop signed 204', () async {
    api.logoutStatus = 401;
    await expectKind(auth.logoutOutcome(), 'invalid_grant');
    expect(await custody.store.readDeviceId(), 'desktopDevice01');
    api.logoutStatus = 204;
    expect(await auth.logoutOutcome(), NativeLogoutOutcome.confirmed);
    expect(api.calls.last, '/auth/desktop/logout');
    expect(api.lastVerified, isTrue);
    expect(await custody.store.readDeviceId(), isNull);
    api.calls.clear();
    expect(await auth.logoutOutcome(), NativeLogoutOutcome.noRegistration);
    expect(api.calls, isEmpty);
  });

  test('desktop journal replay preserves the signed desktop request', () async {
    final prepared = await auth.prepareLogoutReplay('desktopDevice01');
    expect(api.calls, ['/auth/desktop/challenge']);
    expect(await auth.replaySignedLogout('desktopDevice01', prepared), 204);
    expect(await auth.replaySignedLogout('desktopDevice01', prepared), 204);
    expect(api.calls, ['/auth/desktop/challenge', '/auth/desktop/logout', '/auth/desktop/logout']);
    expect(api.bodies[1], api.bodies[2]);
    expect(api.lastVerified, isTrue);
    expect(await custody.store.readDeviceId(), 'desktopDevice01');
  });

  test('every Android sign-in entry is closed and makes no request', () async {
    api.calls.clear();
    await expectKind(auth.signInWithBrowser(), 'platform_unsupported');
    await expectKind(auth.signInWithPasskey(), 'platform_unsupported');
    await expectKind(auth.signInWithGoogle(), 'platform_unsupported');
    await expectKind(auth.signupEmail('a@b.test'), 'platform_unsupported');
    await expectKind(auth.signupBegin('a@b.test', '1'), 'platform_unsupported');
    expect(api.calls, isEmpty);
    expect(await custody.keystore.ensureKey(), pub);
  });

  group('CustodyDesktopPlatform', () {
    test('delegates custody, never authReady, pickers fail closed', () async {
      final p = CustodyDesktopPlatform(
        DesktopOs.linux,
        custody,
        FileImportJournal(FileStateCell(dir, 'journal.json')),
      );
      expect(p.authReady, isFalse);
      expect(p, isA<DesktopPhoneCustody>());
      expect(p.keystore, same(custody.keystore));
      expect(p.store, same(custody.store));
      expect(p.phoneKey, same(custody.phoneKey));
      expect(p.phoneCustody, same(custody.phoneCustody));
      expect((await p.protection()).tier, DesktopProtectionTier.osEncrypted);
      expect(p.recognition, isNull);
      expect(await p.deviceLabel(), isNull);
      expect(p.passkeys.available, isFalse);
      await expectKind(p.passkeys.get('{}'), 'platform_unsupported');
      await expectKind(
        p.browser.run(Uri.parse('https://x.test')),
        'platform_unsupported',
      );
      await expectLater(p.pickImportFile(), throwsA(anything));
      await expectLater(p.saveExportFile('a', 'b'), throwsA(anything));
    });

    test('import journal is durable across instances', () async {
      CustodyDesktopPlatform mk() => CustodyDesktopPlatform(
        DesktopOs.linux,
        custody,
        FileImportJournal(FileStateCell(dir, 'journal.json')),
      );
      final a = ImportAttempt(
        ownerId: 'owner1',
        deviceId: 'device1',
        nonce: 'v2:${'a' * 22}',
        admissionId: 'b' * 22,
        count: 1,
      );
      expect(await mk().importJournal.claim(a), isTrue);
      expect(await mk().importJournal.claim(a), isFalse);
      expect((await mk().importJournal.read())?.encode(), a.encode());
    });

    test('open() fails closed to the unsupported platform', () async {
      final f = File('${dir.path}/afile')..writeAsStringSync('x');
      String? why;
      final p = await CustodyDesktopPlatform.open(
        DesktopOs.linux,
        parent: () async => Directory(f.path),
        onUnavailable: (r) => why = r,
      );
      expect(p, isA<UnsupportedDesktopPlatform>());
      expect(p.authReady, isFalse);
      expect(why, isNotNull);
    });
  });
}
