import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp.dart';
import 'package:otpanda_client/offline_totp/native_workspace_code_reader.dart';
import 'package:otpanda_client/session_contract.dart';

import 'offline_totp/fake_seed_custody.dart';

void main() {
  late FakeSeedCustody custody;
  late NativeWorkspaceCodeReader reader;
  var now = 59000;
  var unlocked = true;
  const entries = [ManagedEntry('entry', 'Example', 'user', true, true)];
  setUp(() async {
    custody = FakeSeedCustody();
    now = 59000;
    unlocked = true;
    reader = NativeWorkspaceCodeReader(
      custody: custody,
      owner: 'owner',
      epoch: 0,
      stillUnlocked: () => unlocked,
      clock: () => now,
    );
    await custody.provision(
      ownerId: 'owner',
      entryId: 'entry',
      seedVersion: 1,
      algorithm: OtpAlgorithm.sha1,
      digits: 8,
      period: 30,
      seed: Uint8List.fromList('12345678901234567890'.codeUnits),
      epoch: 0,
    );
  });
  test('RFC code uses period boundary, not time of read', () async {
    final codes = await reader.read(entries);
    expect(codes.single.value, '94287082');
    expect(codes.single.receivedAt, 30000);
    expect(codes.single.expiresAt, 60000);
    expect(codes.single.active(60000), false);
  });
  test(
    'seven-digit custody codes retain leading zero and exact width',
    () async {
      await custody.provision(
        ownerId: 'owner',
        entryId: 'seven',
        seedVersion: 1,
        algorithm: OtpAlgorithm.sha1,
        digits: 7,
        period: 30,
        seed: Uint8List.fromList('12345678901234567890'.codeUnits),
        epoch: 0,
      );
      final codes = await reader.read([
        const ManagedEntry('seven', 'E', 'A', true, true),
      ]);
      expect(codes.single.value, '4287082');
    },
  );
  test('only visible TOTP entries can generate', () async {
    expect(await reader.read([]), isEmpty);
    expect(
      await reader.read([const ManagedEntry('entry', 'E', 'A', true)]),
      isEmpty,
    );
  });
  test('unlock lifetime and close stop access', () async {
    unlocked = false;
    expect(await reader.read(entries), isEmpty);
    unlocked = true;
    reader.close();
    expect(await reader.read(entries), isEmpty);
  });
  test('locked, corrupt, deleted and disabled never reuse last code', () async {
    expect(await reader.read(entries), hasLength(1));
    custody.locked = true;
    expect(await reader.read(entries), isEmpty);
    custody.locked = false;
    custody.corrupt('owner', 'entry');
    expect(await reader.read(entries), isEmpty);
    await custody.delete('owner', 'entry', seedVersion: 1);
    expect(await reader.read(entries), isEmpty);
    await custody.clearOwner('owner', epoch: 0);
    expect(await reader.read(entries), isEmpty);
  });
  test(
    'display read checks live key use without deriving again in one period',
    () async {
      final display = NativeWorkspaceCodeReader(
        custody: custody,
        owner: 'owner',
        epoch: 0,
        stillUnlocked: () => unlocked,
        clock: () => now,
        reuseWithinPeriod: true,
      );
      final first = (await display.read(entries)).single;
      now = 59500;
      final repeat = (await display.read(entries)).single;
      expect(repeat.value, first.value);
      expect(repeat.expiresAt, first.expiresAt);
      expect(custody.displayDerivations, 1);
      expect(custody.displayKeyChecks, 2);
      expect(custody.generateBatchCalls, 0);
      now = 60000;
      final next = (await display.read(entries)).single;
      expect(next.receivedAt, first.expiresAt);
      expect(next.value, isNot(first.value));
      expect(custody.displayDerivations, 2);
      expect(custody.displayKeyChecks, 3);
    },
  );
  test(
    'readable metadata cannot renew a period after key use is refused',
    () async {
      final display = NativeWorkspaceCodeReader(
        custody: custody,
        owner: 'owner',
        epoch: 0,
        stillUnlocked: () => unlocked,
        clock: () => now,
        reuseWithinPeriod: true,
      );
      expect(await display.read(entries), hasLength(1));
      custody.locked = true;
      expect((await custody.readCatalog('owner')).entries, hasLength(1));
      now = 59500;
      final denied = await display.readWithRouting(entries);
      expect(denied.codes, isEmpty);
      expect(denied.routing, isEmpty);
      expect(custody.displayDerivations, 1);
      expect(custody.displayKeyChecks, 2);
      custody.locked = false;
      expect(await display.read(entries), hasLength(1));
      expect(
        custody.displayDerivations,
        2,
      ); // a refused period lease was discarded
    },
  );
  test('a reuse that crosses expiry does not return the old code', () async {
    final display = NativeWorkspaceCodeReader(
      custody: custody,
      owner: 'owner',
      epoch: 0,
      stillUnlocked: () => unlocked,
      clock: () => now,
      reuseWithinPeriod: true,
    );
    expect(await display.read(entries), hasLength(1));
    custody.afterGenerate = () async {
      now = 60000;
    };
    expect(await display.read(entries), isEmpty);
    expect(custody.displayDerivations, 1);
    expect((await display.read(entries)).single.receivedAt, 60000);
    expect(custody.displayDerivations, 2);
  });
  test('clock rollback refuses until prior time recovered', () async {
    expect(await reader.read(entries), hasLength(1));
    now = 58000;
    expect(await reader.read(entries), isEmpty);
    now = 60000;
    final next = await reader.read(entries);
    expect(next.single.expiresAt, 90000);
  });
  test('wrong epoch refuses catalog', () async {
    final wrong = NativeWorkspaceCodeReader(
      custody: custody,
      owner: 'owner',
      epoch: 1,
      stillUnlocked: () => true,
      clock: () => now,
    );
    expect(await wrong.read(entries), isEmpty);
  });
  for (final action in ['lock', 'delete', 'expire', 'rollback', 'new-read']) {
    test('in-flight code fenced after $action', () async {
      final slow = FakeSeedCustody();
      final started = Completer<void>();
      final release = Completer<void>();
      var pause = true;
      slow.afterGenerate = () async {
        if (pause) {
          pause = false;
          started.complete();
          await release.future;
        }
      };
      await slow.provision(
        ownerId: 'owner',
        entryId: 'entry',
        seedVersion: 1,
        algorithm: OtpAlgorithm.sha1,
        digits: 8,
        period: 30,
        seed: Uint8List.fromList('12345678901234567890'.codeUnits),
        epoch: 0,
      );
      final pendingReader = NativeWorkspaceCodeReader(
        custody: slow,
        owner: 'owner',
        epoch: 0,
        stillUnlocked: () => unlocked,
        clock: () => now,
      );
      final pending = pendingReader.read(entries);
      await started.future;
      switch (action) {
        case 'lock':
          unlocked = false;
        case 'delete':
          await slow.delete('owner', 'entry', seedVersion: 1);
        case 'expire':
          now = 60000;
        case 'rollback':
          now = 58000;
        case 'new-read':
          expect(await pendingReader.read(entries), hasLength(1));
      }
      release.complete();
      expect(await pending, isEmpty);
    });
  }
  test('result never carries seed diagnostics', () {
    expect(reader.toString(), 'NativeWorkspaceCodeReader(redacted)');
  });
  test('a full page of entries generates in one store round trip', () async {
    await custody.provision(
      ownerId: 'owner',
      entryId: 'second',
      seedVersion: 1,
      algorithm: OtpAlgorithm.sha1,
      digits: 8,
      period: 30,
      seed: Uint8List.fromList('12345678901234567890'.codeUnits),
      epoch: 0,
    );
    final codes = await reader.read(const [
      ManagedEntry('entry', 'Example', 'user', true, true),
      ManagedEntry('second', 'Other', 'me', true, true),
    ]);
    expect(codes.map((c) => c.entryId), containsAll(['entry', 'second']));
    expect(custody.generateBatchCalls, 1);
  });
  test('one failing entry never fails the rest of the batch', () async {
    await custody.provision(
      ownerId: 'owner',
      entryId: 'second',
      seedVersion: 1,
      algorithm: OtpAlgorithm.sha1,
      digits: 8,
      period: 30,
      seed: Uint8List.fromList('12345678901234567890'.codeUnits),
      epoch: 0,
    );
    custody.corrupt('owner', 'second');
    final codes = await reader.read(const [
      ManagedEntry('entry', 'Example', 'user', true, true),
      ManagedEntry('second', 'Other', 'me', true, true),
    ]);
    expect(codes.map((c) => c.entryId), ['entry']);
  });
}
