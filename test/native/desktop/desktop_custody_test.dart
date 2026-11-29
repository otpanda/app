import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/import_recovery_journal.dart';
import 'package:otpanda_client/native/desktop/desktop_custody.dart';
import 'package:otpanda_client/native/desktop/desktop_files.dart';
import 'package:otpanda_client/native/desktop/software_key_backend.dart';
import 'package:otpanda_client/native/native_auth.dart';

/// In-memory stand-in for an OS secret store. SYNTHETIC: it proves the custody
/// state machine only, not any OS facility.
class MemVault implements DesktopSecretVault {
  final m = <String, Uint8List>{};
  int failDeletes = 0;
  @override
  Future<Uint8List?> read(String n) async => m[n];
  @override
  Future<void> write(String n, Uint8List v) async =>
      m[n] = Uint8List.fromList(v);
  @override
  Future<void> delete(String n) async {
    if (failDeletes > 0) {
      failDeletes--;
      throw const NativeAuthException('keyring_unavailable');
    }
    m.remove(n);
  }
}

/// Cell whose durability barrier can be switched off (SYNTHETIC: models an OS
/// that cannot confirm the rename reached stable storage).
class _GateCell implements DesktopStateCell {
  _GateCell(this.inner);
  final FileStateCell inner;
  bool durable = true;
  int syncs = 0;
  @override
  Future<bool> sync() async {
    syncs++;
    return durable && await inner.sync();
  }

  @override
  Future<R> transact<R>(
    FutureOr<({String? next, R result})> Function(String?) f,
  ) => inner.transact(f);
}

void main() {
  late Directory dir;
  late MemVault vault;
  DesktopCustody open() => DesktopCustody(
    backend: SecretVaultKeyBackend(vault, 'memory (synthetic)'),
    vault: vault,
    state: FileStateCell(dir, 'custody.json'),
  );
  List<String> keys(MemVault v) =>
      v.m.keys.where((k) => k.startsWith('key/')).toList();
  Future<void> expectKind(Future<Object?> f, String kind) async {
    try {
      await f;
      fail('expected $kind');
    } on NativeAuthException catch (e) {
      expect(e.kind, kind);
    }
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('custody');
    vault = MemVault();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('ensureKey is stable, signs verifiable DER, never replaces', () async {
    final c = open();
    final pub = await c.keystore.ensureKey();
    expect(pub.length, 65);
    expect(await open().keystore.ensureKey(), pub);
    final msg = Uint8List.fromList([1, 2, 3]);
    expect(verifyDer(pub, msg, await c.keystore.signDer(msg)), isTrue);
    // OS loses the key: refuse, never create a different identity.
    vault.m.removeWhere((k, _) => k.startsWith('key/'));
    await expectKind(open().keystore.ensureKey(), 'key_unavailable');
    expect(keys(vault), isEmpty);
    expect((await c.protection()).tier, DesktopProtectionTier.osEncrypted);
  });

  test('phone key: only pending signing; record bound to key', () async {
    final c = open();
    await expectKind(c.phoneKey.signDer(Uint8List(1)), 'phone_key_purpose');
    await expectKind(
      c.phoneKey.signDer(Uint8List(1), pending: true),
      'phone_key_missing',
    );
    await expectKind(c.phoneKey.ensureKey(), 'phone_key_purpose');
    expect(await c.phoneCustody.read(), isNull);
    final pub = await c.phoneKey.beginNewKey();
    expect(await c.phoneCustody.pendingPublicKey(), pub);
    await c.phoneCustody.write('record-1');
    expect(await open().phoneCustody.read(), 'record-1');
    // A recorded request owns its key: no replacement.
    await expectKind(c.phoneKey.beginNewKey(), 'phone_request_in_progress');
    expect(await c.phoneCustody.pendingPublicKey(), pub);
    final m = Uint8List.fromList([9]);
    expect(
      verifyDer(pub, m, await c.phoneKey.signDer(m, pending: true)),
      isTrue,
    );
    // restart clears only the record; key kept.
    await c.phoneCustody.clear();
    expect(await c.phoneCustody.read(), isNull);
    expect(await c.phoneCustody.pendingPublicKey(), pub);
    // A new begin now replaces the unowned key and collects the old one.
    final pub2 = await c.phoneKey.beginNewKey();
    expect(pub2, isNot(pub));
    expect(keys(vault).length, 1);
  });

  test(
    'adoptPhone is atomic, bound, idempotent, refuses other identities',
    () async {
      final c = open();
      final old = await c.keystore.ensureKey();
      await c.store.writeDeviceId('oldDevice0001');
      final pub = await c.phoneKey.beginNewKey();
      await c.phoneCustody.write('rec');
      await expectKind(
        c.adoptPhone('newDevice0002', Uint8List.fromList(old)),
        'phone_identity_changed',
      );
      final wrong = Uint8List.fromList([4, ...List.filled(64, 7)]);
      await expectKind(
        c.adoptPhone('newDevice0002', wrong),
        'phone_key_changed',
      );
      expect(await c.store.readDeviceId(), 'oldDevice0001');
      await c.adoptPhone('newDevice0002', pub);
      expect(await c.store.readDeviceId(), 'newDevice0002');
      expect(await c.keystore.ensureKey(), pub);
      expect(await c.phoneCustody.read(), isNull);
      expect(vault.m.keys.where((k) => k.startsWith('phone/')), isEmpty);
      expect(keys(vault).length, 1, reason: 'old key deleted after commit');
      // exact replay ok, other id refused
      await c.adoptPhone('newDevice0002', pub);
      await expectKind(
        c.adoptPhone('otherDevice03', pub),
        'phone_identity_changed',
      );
      expect(await c.store.readDeviceId(), 'newDevice0002');
    },
  );

  test('crash after manifest commit: retry completes cleanup', () async {
    final c = open();
    await c.keystore.ensureKey();
    final pub = await c.phoneKey.beginNewKey();
    await c.phoneCustody.write('rec');
    vault.failDeletes =
        1; // first garbage delete fails: process "dies" after commit
    await expectKind(c.adoptPhone('newDevice0002', pub), 'keyring_unavailable');
    // New process: committed identity visible, old key still present as garbage.
    final c2 = open();
    expect(await c2.store.readDeviceId(), 'newDevice0002');
    expect(await c2.keystore.ensureKey(), pub);
    await c2.adoptPhone('newDevice0002', pub); // replay finishes collection
    expect(keys(vault).length, 1);
    expect(vault.m.keys.where((k) => k.startsWith('phone/')), isEmpty);
  });

  test('interrupted creation is retried, leaked key collected', () async {
    final failing = _FailCreate(vault);
    final c = DesktopCustody(
      backend: failing,
      vault: vault,
      state: FileStateCell(dir, 'custody.json'),
    );
    await expectKind(c.phoneKey.beginNewKey(), 'unavailable');
    final c2 = open(); // different backend object, same id
    final pub = await c2.phoneKey.beginNewKey();
    expect(pub.length, 65);
    expect(keys(vault).length, 1);
  });

  test('two instances racing create leave exactly one key', () async {
    final a = open(), b = open();
    final r = await Future.wait([
      a.phoneKey.beginNewKey().then<Object>(
        (v) => v,
        onError: (e) => e as Object,
      ),
      b.phoneKey.beginNewKey().then<Object>(
        (v) => v,
        onError: (e) => e as Object,
      ),
    ]);
    expect(r.whereType<Uint8List>().length, greaterThanOrEqualTo(1));
    final c = open();
    final cur = await c.phoneCustody.pendingPublicKey();
    expect(
      r.whereType<Uint8List>().any((p) => p.toString() == cur.toString()),
      isTrue,
    );
    await c.protection();
    await c.keystore.ensureKey(); // collects
    expect(keys(vault).length, 2, reason: 'one phone key and one active key');
  });

  test('unreadable manifest is an error, never an empty state', () async {
    await open().keystore.ensureKey();
    File('${dir.path}/custody.json').writeAsStringSync('{"v":2}');
    await expectKind(open().keystore.ensureKey(), 'custody_unreadable');
    expect(keys(vault).length, 1);
  });

  test('general pending key commit replaces active and collects old', () async {
    final c = open();
    final a = await c.keystore.ensureKey();
    final p = await c.keystore.beginNewKey();
    expect(await c.keystore.hasPendingKey(), isTrue);
    final m = Uint8List.fromList([5]);
    expect(verifyDer(p, m, await c.keystore.signDer(m, pending: true)), isTrue);
    expect(verifyDer(a, m, await c.keystore.signDer(m)), isTrue);
    await c.keystore.commitNewKey();
    expect(await c.keystore.ensureKey(), p);
    expect(keys(vault).length, 1);
    await c.keystore.beginNewKey();
    await c.keystore.discardNewKey();
    expect(await c.keystore.hasPendingKey(), isFalse);
    expect(keys(vault).length, 1);
  });

  test('journal compare-and-set and corrupt record', () async {
    final j = FileImportJournal(FileStateCell(dir, 'journal.json'));
    final a = ImportAttempt(
      ownerId: 'owner1',
      deviceId: 'device1',
      nonce: 'v2:${'a' * 22}',
      admissionId: 'b' * 22,
      count: 3,
    );
    expect(await j.read(), isNull);
    expect(await j.claim(a), isTrue);
    expect(await j.claim(a), isFalse);
    expect(
      (await FileImportJournal(
        FileStateCell(dir, 'journal.json'),
      ).read())!.encode(),
      a.encode(),
    );
    final t = a.terminal('saved');
    expect(await j.replace(t, t), isFalse);
    expect(await j.replace(a, t), isTrue);
    expect(await j.clear(a), isFalse);
    expect(await j.clear(t), isTrue);
    expect(await j.read(), isNull);
    File('${dir.path}/journal.json').writeAsStringSync('garbage');
    await expectLater(j.read(), throwsFormatException);
    expect(await j.claim(a).then((_) => true, onError: (_) => false), isFalse);
  });

  test(
    'adoption refuses if identity moved while the request was pending',
    () async {
      final c = open();
      final pub = await c.phoneKey.beginNewKey();
      await c.phoneCustody.write('rec');
      await c.store.writeDeviceId('intruder00001'); // another sign-in lands
      await expectKind(
        c.adoptPhone('newDevice0002', pub),
        'phone_identity_changed',
      );
      expect(await c.store.readDeviceId(), 'intruder00001');
      expect(
        await c.phoneCustody.pendingPublicKey(),
        pub,
        reason: 'pending kept',
      );
      expect(await c.phoneCustody.read(), 'rec', reason: 'record kept');
      // Same for an active key change.
      final c2 = open();
      await c2.store.clear();
      await c2.keystore.ensureKey();
      await expectKind(
        c2.adoptPhone('newDevice0002', pub),
        'phone_identity_changed',
      );
      expect(await c2.phoneCustody.pendingPublicKey(), pub);
    },
  );

  test(
    'keys are not deleted until the manifest is confirmed durable',
    () async {
      final gate = _GateCell(FileStateCell(dir, 'custody.json'));
      DesktopCustody mk(DesktopStateCell s) => DesktopCustody(
        backend: SecretVaultKeyBackend(vault, 'memory (synthetic)'),
        vault: vault,
        state: s,
      );
      final c = mk(gate);
      await c.keystore.ensureKey();
      final pub = await c.phoneKey.beginNewKey();
      await c.phoneCustody.write('rec');
      final before = File('${dir.path}/custody.json').readAsStringSync();
      gate.durable = false;
      await c.adoptPhone('newDevice0002', pub);
      expect(keys(vault).length, 2, reason: 'old key retained, no durability');
      expect(vault.m.keys.where((k) => k.startsWith('phone/')).length, 1);
      // Power loss: the rename is lost, the pre-adoption manifest returns.
      File('${dir.path}/custody.json').writeAsStringSync(before);
      final c2 = mk(FileStateCell(dir, 'custody.json'));
      expect(await c2.store.readDeviceId(), isNull);
      expect(
        await c2.keystore.ensureKey(),
        isNot(pub),
        reason: 'old key still usable',
      );
      expect(await c2.phoneCustody.pendingPublicKey(), pub);
      // With a confirmed barrier the retry commits and collects.
      await c2.adoptPhone('newDevice0002', pub);
      expect(keys(vault).length, 1);
    },
  );

  test('state files are owner-only on POSIX', () async {
    final c = open();
    await c.keystore.ensureKey();
    if (Platform.isWindows) return;
    String mode(FileSystemEntity e) =>
        (e.statSync().mode & 0x1ff).toRadixString(8);
    expect(mode(dir), '700');
    expect(mode(File('${dir.path}/custody.json')), '600');
    expect(mode(File('${dir.path}/custody.json.lock')), '600');
    final j = FileImportJournal(FileStateCell(dir, 'journal.json'));
    final a = ImportAttempt(
      ownerId: 'owner1',
      deviceId: 'device1',
      nonce: 'v2:${'a' * 22}',
      admissionId: 'b' * 22,
      count: 1,
    );
    expect(await j.claim(a), isTrue);
    expect(mode(File('${dir.path}/journal.json')), '600');
    expect(
      dir.listSync().where((e) => e.path.contains('.tmp')),
      isEmpty,
      reason: 'no temp file left',
    );
  });

  test(
    'same-process cells on one path exclude each other; stale temp swept',
    () async {
      File('${dir.path}/ctr.json.tmp123').writeAsStringSync('half');
      Future<void> bump() =>
          FileStateCell(dir, 'ctr.json').transact((raw) async {
            final n = raw == null ? 0 : int.parse(raw);
            await Future<void>.delayed(const Duration(milliseconds: 2));
            return (next: '${n + 1}', result: null);
          });
      await Future.wait(List.generate(20, (_) => bump()));
      expect(File('${dir.path}/ctr.json').readAsStringSync(), '20');
      expect(File('${dir.path}/ctr.json.tmp123').existsSync(), isFalse);
    },
  );
}

class _FailCreate implements DesktopKeyBackend {
  _FailCreate(this.v);
  final MemVault v;
  @override
  String get id => 'vault-p256';
  @override
  Future<CreatedDesktopKey> create(String keyId) async =>
      throw const NativeAuthException('unavailable');
  @override
  Future<Uint8List?> publicKey(String keyId) async => null;
  @override
  Future<Uint8List> signDer(String keyId, Uint8List m) async =>
      throw StateError('x');
  @override
  Future<void> delete(String keyId) async {}
}
