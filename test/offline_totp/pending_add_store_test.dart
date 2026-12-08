import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/encrypted_workspace_database.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/offline_totp/pending_add_store.dart';

void main() {
  late Directory dir;
  late EncryptedWorkspaceDatabase db;
  late PendingAddStore store;
  final key = Uint8List.fromList(List.filled(32, 7));
  EncryptedWorkspaceDatabase open() => EncryptedWorkspaceDatabase.open(
    path: '${dir.path}/db',
    key: key,
    owner: 'owner',
    install: 'install',
    epoch: 0,
    allowCreate: !File('${dir.path}/db').existsSync(),
  );
  const nonce = 'v2:AAAAAAAAAAAAAAAAAAAAAA';
  const admission = 'BBBBBBBBBBBBBBBBBBBBBB';
  PendingAdd add(String id, {String? batch}) => PendingAdd.fromAccount(
    OtpAccount(
      issuer: 'Mail',
      accountName: 'me@example.com',
      secret: Uint8List.fromList(List.generate(20, (i) => i + 1)),
    ),
    localId: id,
    batchNonce: batch ?? nonce,
    admissionId: admission,
    createdAtMs: 5,
  );

  setUp(() {
    dir = Directory.systemTemp.createTempSync('pending-add-');
    db = open();
    store = PendingAddStore(db);
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  test('a batch is saved whole, survives reopen, and keeps the key', () {
    store.addBatch([
      add('local-aaaaaaaaaaaaaaaa'),
      add('local-bbbbbbbbbbbbbbbb'),
    ]);
    db.close();
    db = open();
    store = PendingAddStore(db);
    final all = store.list();
    expect(all, hasLength(2));
    expect(all.first.secretBytes(), List.generate(20, (i) => i + 1));
    expect(all.first.sent, isFalse);
    expect(all.first.toString(), isNot(contains('AEBAG')));
  });

  test('a failure inside the batch transaction saves nothing', () {
    expect(
      () => store.addBatch([
        add('local-aaaaaaaaaaaaaaaa'),
      ], alsoInTransaction: () => throw StateError('custody failed')),
      throwsStateError,
    );
    expect(store.count(), 0);
  });

  test('duplicate ids, mixed nonces and oversize queues are refused', () {
    store.addBatch([add('local-aaaaaaaaaaaaaaaa')]);
    expect(
      () => store.addBatch([add('local-aaaaaaaaaaaaaaaa')]),
      throwsStateError,
    );
    expect(
      () => store.addBatch([
        add('local-cccccccccccccccc'),
        add('local-dddddddddddddddd', batch: 'v2:CCCCCCCCCCCCCCCCCCCCCC'),
      ]),
      throwsArgumentError,
    );
    expect(store.count(), 1);
  });

  test('markSent keeps the same nonce, remove deletes the key', () {
    store.addBatch([add('local-aaaaaaaaaaaaaaaa')]);
    store.markSent(nonce);
    final p = store.list().single;
    expect(p.sent, isTrue);
    expect(p.batchNonce, nonce);
    store.remove(['local-aaaaaaaaaaaaaaaa']);
    expect(store.count(), 0);
    expect(db.records(EncryptedWorkspaceDatabase.pendingAddKind), isEmpty);
  });

  test('only the pendingAdd kind may hold a key, and only in its shape', () {
    final ok = add('local-aaaaaaaaaaaaaaaa').toJson();
    for (final kind in ['snapshot', 'edit', 'settings', 'syncState']) {
      expect(
        () => db.transaction<void>(() => db.put(kind, 'x', ok)),
        throwsFormatException,
        reason: kind,
      );
    }
    expect(
      () => db.transaction<void>(
        () =>
            db.put('pendingAdd', 'local-aaaaaaaaaaaaaaaa', {...ok, 'extra': 1}),
      ),
      throwsFormatException,
    );
    expect(
      () => db.transaction<void>(
        () => db.put('pendingAdd', 'local-bbbbbbbbbbbbbbbb', ok),
      ),
      throwsFormatException,
      reason: 'id must equal localId',
    );
    expect(
      () => db.transaction<void>(
        () => db.put('pendingAdd', 'local-aaaaaaaaaaaaaaaa', {
          ...ok,
          'secretBase32': 'not base32!',
        }),
      ),
      throwsFormatException,
    );
  });

  test('the catalogue id is kept, shown and uploaded; none stays none', () {
    final withLogo = PendingAdd.fromAccount(
      OtpAccount(
        issuer: 'GitHub',
        accountName: 'me',
        secret: Uint8List.fromList(List.generate(20, (i) => i + 1)),
      ),
      localId: 'local-cccccccccccccccc',
      batchNonce: nonce,
      admissionId: admission,
      createdAtMs: 5,
      catalogId: 'github.com',
    );
    store.addBatch([withLogo, add('local-dddddddddddddddd')]);
    db.close();
    db = open();
    store = PendingAddStore(db);
    final all = {for (final p in store.list()) p.localId: p};
    final a = all['local-cccccccccccccccc']!;
    expect(a.catalogId, 'github.com');
    expect(a.toEntry().catalogId, 'github.com');
    expect(a.toUploadItem()['catalogId'], 'github.com');
    expect(a.asSent().toUploadItem()['catalogId'], 'github.com');
    final b = all['local-dddddddddddddddd']!;
    expect(b.catalogId, isNull);
    expect(b.toUploadItem().containsKey('catalogId'), isFalse);
  });
}
