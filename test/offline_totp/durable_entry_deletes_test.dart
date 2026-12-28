import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/durable_entry_deletes.dart';
import 'package:otpanda_client/offline_totp/encrypted_workspace_database.dart';
import 'package:otpanda_client/offline_totp/workspace_edit_journal.dart';

void main() {
  late Directory dir;
  late String path;
  late EncryptedWorkspaceDatabase db;
  EncryptedWorkspaceDatabase open() => EncryptedWorkspaceDatabase.open(
    path: path,
    key: Uint8List(32),
    owner: 'owner',
    install: 'install',
    epoch: 1,
    allowCreate: !File(path).existsSync(),
  );
  setUp(() {
    dir = Directory.systemTemp.createTempSync('otpanda-entry-deletes-');
    path = '${dir.path}/db';
    db = open();
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  EditStamp stamp(int ms, String op) => EditStamp(ms, 'install', op);

  // #473: a deletion queued offline is durable and keeps the incarnation it was
  // queued against, so a recreated key is never confused with the deleted one.
  test('a queued delete survives a reopen', () {
    final deletes = DurableEntryDeletes(db);
    expect(
      deletes.queue(
        entryId: 'entry',
        incarnation: 'inc-1',
        stamp: stamp(42, 'op-1'),
      ),
      isTrue,
    );
    db.close();
    db = open();
    final restored = DurableEntryDeletes(db).pending();
    expect(restored, hasLength(1));
    expect(restored.single.entryId, 'entry');
    expect(restored.single.incarnation, 'inc-1');
    expect(restored.single.stamp.editedAtMs, 42);
    expect(restored.single.stamp.operationId, 'op-1');
  });

  // app#722 review: the run of refusals lives on the record, so a restart
  // cannot turn a run into a single reply and drop an intent the server might
  // still accept.
  test('the refusal run is counted on the record and survives a reopen', () {
    final deletes = DurableEntryDeletes(db);
    deletes.queue(
      entryId: 'entry',
      incarnation: 'inc-1',
      stamp: stamp(42, 'op-1'),
    );
    expect(deletes.forEntry('entry')!.refusals, 0);
    expect(deletes.countRefusal('entry'), 1);
    expect(deletes.countRefusal('entry'), 2);
    db.close();
    db = open();
    final reopened = DurableEntryDeletes(db);
    expect(reopened.forEntry('entry')!.refusals, 2);
    expect(reopened.resetRefusals('entry'), isTrue);
    expect(reopened.forEntry('entry')!.refusals, 0);
    expect(reopened.resetRefusals('entry'), isFalse,
        reason: 'nothing to break when the run is already zero');
    expect(reopened.countRefusal('missing'), 0);
  });

  // A record written before the count existed has six fields; it reads back as
  // a record that has not been refused yet.
  test('a record from before the refusal count reads back at zero', () {
    db.transaction(
      () => db.put('entryDelete', 'entry', {
        'entryId': 'entry',
        'incarnation': 'inc-1',
        'editedAtMs': 42,
        'deviceId': 'install',
        'operationId': 'op-1',
        'restoreRequested': true,
      }),
    );
    final record = DurableEntryDeletes(db).pending().single;
    expect(record.restoreRequested, isTrue);
    expect(record.refusals, 0);
  });

  test('a second queue for the same entry keeps the first record', () {
    final deletes = DurableEntryDeletes(db);
    expect(
      deletes.queue(
        entryId: 'entry',
        incarnation: 'inc-1',
        stamp: stamp(42, 'op-1'),
      ),
      isTrue,
    );
    expect(
      deletes.queue(
        entryId: 'entry',
        incarnation: 'inc-2',
        stamp: stamp(43, 'op-2'),
      ),
      isFalse,
    );
    expect(deletes.forEntry('entry')!.incarnation, 'inc-1');
    expect(deletes.pending(), hasLength(1));
  });

  test('clearing removes the record and nothing else', () {
    final deletes = DurableEntryDeletes(db);
    deletes.queue(
      entryId: 'entry',
      incarnation: 'inc-1',
      stamp: stamp(42, 'op-1'),
    );
    deletes.queue(
      entryId: 'other',
      incarnation: 'inc-9',
      stamp: stamp(43, 'op-2'),
    );
    expect(deletes.clear('entry'), isTrue);
    expect(deletes.clear('entry'), isFalse);
    expect(deletes.pending().single.entryId, 'other');
  });

  test('an empty entry or incarnation is refused', () {
    final deletes = DurableEntryDeletes(db);
    expect(
      deletes.queue(entryId: '', incarnation: 'inc-1', stamp: stamp(1, 'op')),
      isFalse,
    );
    expect(
      deletes.queue(entryId: 'entry', incarnation: '', stamp: stamp(1, 'op')),
      isFalse,
    );
    expect(deletes.pending(), isEmpty);
  });
}
