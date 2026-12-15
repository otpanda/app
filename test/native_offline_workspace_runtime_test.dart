import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_offline_enrollment.dart';
import 'package:otpanda_client/local_codes_display.dart';
import 'package:otpanda_client/offline_totp/seed_enrollment_coordinator.dart';
import 'package:otpanda_client/offline_totp/seed_sync_channel.dart';
import 'package:otpanda_client/offline_totp.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/secret_store.dart';
import 'package:otpanda_client/session_contract.dart';

import 'offline_totp/fake_seed_custody.dart';
import 'offline_totp/seed_enrollment_coordinator_test.dart'
    show FakeNative, FakeApi, FakePasskey;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late FakeSecretStore keys;
  late FakeSeedCustody custody;
  late NativeOfflineWorkspaceRuntime runtime;
  var now = 59000;
  var unlocked = true;
  Future<void> open({bool fresh = false, String owner = 'owner'}) =>
      runtime.open(
        keys: keys,
        custody: custody,
        namespace: 'workspace',
        path: '${dir.path}/db',
        owner: owner,
        install: 'install',
        epoch: 0,
        admittedFreshWorkspace: fresh,
        stillLocallyUnlocked: () => unlocked,
      );
  NativeWorkspaceSnapshot saved() => NativeWorkspaceSnapshot(
    ownerId: 'owner',
    installId: 'install',
    epoch: 0,
    savedAtMs: 59000,
    entries: [
      const ManagedEntry('entry', 'Local service', 'me', true, true),
      const ManagedEntry('shared', 'Shared', 'them', false, true),
    ],
    codes: [
      ReceivedCode.fromJson({
        'entryId': 'entry',
        'code': 'stale1',
        'receivedAt': 59000,
        'expiresAt': 70000,
      }),
      ReceivedCode.fromJson({
        'entryId': 'shared',
        'code': '654321',
        'receivedAt': 59000,
        'expiresAt': 60000,
      }),
    ],
    sources: [],
    unassigned: [],
  );
  setUp(() async {
    dir = Directory.systemTemp.createTempSync('local-runtime-');
    keys = FakeSecretStore();
    custody = FakeSeedCustody();
    now = 59000;
    unlocked = true;
    runtime = NativeOfflineWorkspaceRuntime(clock: () => now);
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
  tearDown(() {
    runtime.dispose();
    dir.deleteSync(recursive: true);
  });
  test('display reuse is fenced by mount, snapshot and lock, not the session transport', () async {
    await open(fresh: true);
    runtime.publishAuthenticated(saved());
    final mountA = LocalCodesDisplayScope(), mountB = LocalCodesDisplayScope();
    final first = await runtime.readLocalDisplay('owner', mount: mountA);
    expect(first!.codes.single.value, '94287082');
    expect(custody.displayDerivations, 1);
    final repeat = await runtime.readLocalDisplay('owner', mount: mountA);
    expect(repeat!.codes.single.value, '94287082');
    expect(custody.displayDerivations, 1);
    expect(custody.displayKeyChecks, 2);
    await runtime.readLocalDisplay('owner', mount: mountB);
    expect(first.current(), isFalse);
    expect(repeat.current(), isFalse);
    expect(custody.displayDerivations, 2);
    runtime.clearDisplayReuse();
    await runtime.readLocalDisplay('owner', mount: mountB);
    expect(custody.displayDerivations, 3);
    runtime.publishAuthenticated(saved());
    expect(first.current(), isFalse);
    await runtime.readLocalDisplay('owner', mount: mountB);
    expect(custody.displayDerivations, 4);
    runtime.lock();
    expect(await runtime.readLocalDisplay('owner', mount: mountB), isNull);
    expect(custody.displayKeyChecks, 5);
  });
  test(
    'cold open without any session restores encrypted metadata and local codes',
    () async {
      await open(fresh: true);
      runtime.publishAuthenticated(saved());
      runtime.lock();
      await open();
      expect(runtime.phase, NativeOfflineWorkspacePhase.ready);
      expect(runtime.snapshot!.entries.first.service, 'Local service');
      expect(
        runtime.visibleCodes.map((c) => c.value),
        containsAll(['94287082', '654321']),
      );
      now = 60000;
      await runtime.refreshLocalCodes();
      expect(runtime.visibleCodes.single.expiresAt, 90000);
    },
  );
  test('locked custody never falls back to cached own TOTP code', () async {
    await open(fresh: true);
    runtime.publishAuthenticated(saved());
    custody.locked = true;
    await runtime.refreshLocalCodes();
    expect(runtime.visibleCodes.map((c) => c.entryId), ['shared']);
  });
  test('lock immediately hides metadata and codes and closes cache', () async {
    await open(fresh: true);
    runtime.publishAuthenticated(saved());
    await runtime.refreshLocalCodes();
    unlocked = false;
    expect(runtime.snapshot, isNull);
    expect(runtime.visibleCodes, isEmpty);
    expect(() => runtime.publishAuthenticated(saved()), throwsStateError);
    runtime.lock();
    expect(runtime.phase, NativeOfflineWorkspacePhase.locked);
  });
  test('wrong owner never resets healthy ciphertext', () async {
    await open(fresh: true);
    runtime.publishAuthenticated(saved());
    runtime.lock();
    final before = File('${dir.path}/db').readAsBytesSync();
    await open(owner: 'other');
    expect(runtime.phase, NativeOfflineWorkspacePhase.unavailable);
    expect(File('${dir.path}/db').readAsBytesSync(), before);
    expect(keys.creates, 1);
  });
  test(
    'a projected snapshot cannot change the mounted custody scope',
    () async {
      await open(fresh: true);
      final prior = saved();
      runtime.publishAuthenticated(prior);
      await runtime.refreshLocalCodes();
      for (final (owner, install, epoch) in [
        ('other', prior.installId, prior.epoch),
        (prior.ownerId, 'other', prior.epoch),
        (prior.ownerId, prior.installId, prior.epoch + 1),
      ]) {
        final altered = NativeWorkspaceSnapshot(
          ownerId: owner,
          installId: install,
          epoch: epoch,
          savedAtMs: prior.savedAtMs,
          entries: prior.entries,
          codes: prior.codes,
          sources: prior.sources,
          unassigned: prior.unassigned,
        );
        expect(() => runtime.adoptLocalSnapshot(altered), throwsStateError);
        expect(identical(runtime.snapshot, prior), isTrue);
      }
    },
  );

  test(
    'held local digits follow current entry eligibility after projection',
    () async {
      await open(fresh: true);
      final prior = saved();
      runtime.publishAuthenticated(prior);
      await runtime.refreshLocalCodes();
      expect(runtime.visibleCodes.map((c) => c.entryId), contains('entry'));
      void project(List<ManagedEntry> entries) => runtime.adoptLocalSnapshot(
        NativeWorkspaceSnapshot(
          ownerId: prior.ownerId,
          installId: prior.installId,
          epoch: prior.epoch,
          savedAtMs: prior.savedAtMs,
          entries: entries,
          codes: prior.codes.where(
            (c) => entries.any((e) => e.id == c.entryId),
          ),
          sources: prior.sources,
          unassigned: prior.unassigned,
        ),
      );
      project([
        const ManagedEntry('entry', 'Renamed', 'me', true, true),
        prior.entries.last,
      ]);
      expect(runtime.visibleCodes.map((c) => c.entryId), contains('entry'));
      project([prior.entries.last]);
      expect(runtime.visibleCodes.map((c) => c.entryId), ['shared']);
      project(prior.entries.take(1).toList());
      expect(runtime.visibleCodes, isEmpty);
    },
  );

  test(
    'projection digit policy still holds after a fresh local refresh',
    () async {
      await open(fresh: true);
      await custody.provision(
        ownerId: 'owner',
        entryId: 'neighbor',
        seedVersion: 1,
        algorithm: OtpAlgorithm.sha1,
        digits: 8,
        period: 30,
        seed: Uint8List.fromList('09876543210987654321'.codeUnits),
        epoch: 0,
      );
      final prior = saved();
      const neighbor = ManagedEntry(
        'neighbor',
        'Neighbor',
        'me',
        true,
        true,
        null,
        null,
        8,
      );
      NativeWorkspaceSnapshot project(int digits) => NativeWorkspaceSnapshot(
        ownerId: prior.ownerId,
        installId: prior.installId,
        epoch: prior.epoch,
        savedAtMs: prior.savedAtMs,
        entries: [
          ManagedEntry(
            'entry',
            'Local service',
            'me',
            true,
            true,
            null,
            null,
            digits,
          ),
          neighbor,
        ],
        codes: [],
        sources: [],
        unassigned: [],
      );
      runtime.publishAuthenticated(project(8));
      await runtime.refreshLocalCodes();
      expect(
        runtime.visibleCodes.map((c) => c.entryId),
        unorderedEquals(['entry', 'neighbor']),
      );
      runtime.adoptLocalSnapshot(project(6));
      expect(runtime.visibleCodes.map((c) => c.entryId), ['neighbor']);
      final count = custody.generateBatchCalls;
      await runtime.refreshLocalCodes();
      expect(custody.generateBatchCalls, count + 1);
      expect(runtime.visibleCodes.map((c) => c.entryId), ['neighbor']);
    },
  );

  test('missing key on established workspace remains unavailable', () async {
    await open(fresh: true);
    runtime.publishAuthenticated(saved());
    runtime.lock();
    await keys.delete('workspace');
    await open();
    expect(runtime.phase, NativeOfflineWorkspacePhase.unavailable);
    expect(keys.creates, 1);
  });
  test('local batch body covers every entry in one store round trip', () async {
    await open(fresh: true);
    runtime.publishAuthenticated(saved());
    final before = custody.generateBatchCalls;
    final body = await runtime.localBatchBody(
      const ['entry', 'shared'],
      windowSeconds: 60,
      fromSeconds: 0,
    );
    expect(custody.generateBatchCalls - before, 1);
    final doc = jsonDecode(body!) as Map<String, Object?>;
    final entries = doc['entries']! as List<Object?>;
    final entry = entries.single as Map<String, Object?>;
    expect(entry['entryId'], 'entry');
    expect(entry['codes'], hasLength(3));
    expect(entry['validFrom'], 30);
    expect(doc['omitted'], [
      {'entryId': 'shared', 'reason': 'unavailable'},
    ]);
  });
  for (final change in ['removal', 'replacement', 'pending removal']) {
    test(
      'only unchanged custody rows survive a pending local batch: $change',
      () async {
        await open(fresh: true);
        runtime.publishAuthenticated(saved());
        await custody.provision(
          ownerId: 'owner',
          entryId: 'unchanged',
          seedVersion: 1,
          algorithm: OtpAlgorithm.sha1,
          digits: 8,
          period: 30,
          seed: Uint8List.fromList('12345678901234567890'.codeUnits),
          epoch: 0,
        );
        final entered = Completer<void>(), release = Completer<void>();
        custody.afterGenerate = () {
          if (!entered.isCompleted) entered.complete();
          return release.future;
        };
        final batch = runtime.localBatchBody(
          ['entry', 'unchanged'],
          windowSeconds: 1,
          fromSeconds: 0,
        );
        await entered.future;
        if (change == 'replacement') {
          await custody.provision(
            ownerId: 'owner',
            entryId: 'entry',
            seedVersion: 2,
            algorithm: OtpAlgorithm.sha1,
            digits: 8,
            period: 30,
            seed: Uint8List.fromList('09876543210987654321'.codeUnits),
            epoch: 0,
          );
          final catalog = await custody.readCatalog('owner');
          expect(
            catalog.entries
                .singleWhere((e) => e.entryId == 'entry')
                .seedVersion,
            2,
          );
        } else {
          custody.locked = change == 'pending removal';
          await custody.delete('owner', 'entry', seedVersion: 1);
          final catalog = await custody.readCatalog('owner');
          expect(
            catalog.pendingPurge.contains('entry'),
            change == 'pending removal',
          );
          custody.locked = false;
        }
        release.complete();
        final doc = jsonDecode((await batch)!) as Map<String, Object?>;
        expect((doc['entries'] as List).map((e) => e['entryId']), [
          'unchanged',
        ]);
        expect(doc['omitted'], [
          {'entryId': 'entry', 'reason': 'unavailable'},
        ]);
      },
    );
  }
  for (final unreadable in [false, true]) {
    test(
      'pending local batch refuses changed or unreadable owner state: $unreadable',
      () async {
        await open(fresh: true);
        runtime.publishAuthenticated(saved());
        final entered = Completer<void>(), release = Completer<void>();
        custody.afterGenerate = () {
          if (!entered.isCompleted) entered.complete();
          return release.future;
        };
        final batch = runtime.localBatchBody(
          ['entry'],
          windowSeconds: 1,
          fromSeconds: 0,
        );
        await entered.future;
        if (unreadable) {
          custody.metadataDown = true;
        } else {
          await custody.purgeOwner('owner', epoch: 0);
        }
        release.complete();
        expect(await batch, isNull);
      },
    );
  }
  test('confirmed epoch retirement clears a visible result and fences entered generation', () async {
    await open(fresh: true);
    runtime.publishAuthenticated(saved());
    await runtime.refreshLocalCodes();
    final held = await runtime.localBatch(
      ['entry'],
      windowSeconds: 30,
      fromSeconds: 0,
    );
    expect(held?.retired(), isFalse);
    final entered = Completer<void>(), release = Completer<void>();
    custody.afterGenerate = () {
      if (!entered.isCompleted) entered.complete();
      return release.future;
    };
    final pending = runtime.refreshLocalCodes();
    await entered.future;
    runtime.retireLocalCodesThrough('other', 0);
    expect(held?.retired(), isFalse);
    await custody.purgeOwner('owner', epoch: 0);
    runtime.retireLocalCodesThrough('owner', 0);
    expect(held?.retired(), isTrue);
    expect(runtime.visibleCodes.map((c) => c.entryId), ['shared']);
    release.complete();
    await pending;
    expect(runtime.visibleCodes.map((c) => c.entryId), ['shared']);
  });
  test(
    'late retirement does not clear the same owner replacement epoch',
    () async {
      await custody.purgeOwner('owner', epoch: 0);
      await custody.provision(
        ownerId: 'owner',
        entryId: 'entry',
        seedVersion: 2,
        algorithm: OtpAlgorithm.sha1,
        digits: 8,
        period: 30,
        seed: Uint8List.fromList('12345678901234567890'.codeUnits),
        epoch: 1,
      );
      await runtime.open(
        keys: keys,
        custody: custody,
        namespace: 'replacement',
        path: '${dir.path}/replacement',
        owner: 'owner',
        install: 'install',
        epoch: 1,
        admittedFreshWorkspace: true,
        stillLocallyUnlocked: () => unlocked,
      );
      final prior = saved();
      runtime.publishAuthenticated(
        NativeWorkspaceSnapshot(
          ownerId: prior.ownerId,
          installId: prior.installId,
          epoch: 1,
          savedAtMs: prior.savedAtMs,
          entries: prior.entries,
          codes: prior.codes,
          sources: prior.sources,
          unassigned: prior.unassigned,
        ),
      );
      await runtime.refreshLocalCodes();
      final held = await runtime.localBatch(
        ['entry'],
        windowSeconds: 30,
        fromSeconds: 0,
      );
      expect(held?.retired(), isFalse);
      runtime.retireLocalCodesThrough('owner', 0);
      expect(held?.retired(), isFalse);
      expect(runtime.visibleCodes.any((c) => c.entryId == 'entry'), isTrue);
    },
  );
  test('Settings opt-out receipt clears held and pending local Codes before physical cleanup', () async {
    await open(fresh: true);
    runtime.publishAuthenticated(saved());
    await runtime.refreshLocalCodes();
    expect(runtime.visibleCodes.map((code) => code.entryId), contains('entry'));
    final held = await runtime.localBatch(
      const ['entry'],
      windowSeconds: 30,
      fromSeconds: 0,
    );
    expect(held?.retired(), isFalse);
    final started = Completer<void>(), finish = Completer<void>();
    custody.afterGenerate = () {
      if (!started.isCompleted) started.complete();
      return finish.future;
    };
    final pending = runtime.refreshLocalCodes();
    await started.future;
    const channel = MethodChannel('test-opt-out-custody');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'syncEnrollmentJournal') return null;
      expect(call.method, 'syncErase');
      expect(call.arguments, {
        'owner': 'owner',
        'epoch': 0,
        'trigger': 'disable',
      });
      final erased = await custody.clearOwner('owner', epoch: 0);
      expect(erased.denied, isTrue);
      return {
        'seedsPurged': false,
        'keyDeleted': false,
        'epoch': 1,
        'retiredThrough': 0,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final enrollment = NativeOfflineEnrollment(
      enrollment: SeedEnrollmentCoordinator(
        native: FakeNative(),
        api: FakeApi(),
        passkey: FakePasskey(),
        isCurrent: (_) async => true,
      ),
      custody: custody,
      sync: SeedSyncChannel(channel),
      isCurrent: (_) async => true,
      installId: () async => 'I' * 43,
      onRetired: runtime.retireLocalCodesThrough,
      onEraseCheck: runtime.setEraseCheck,
    );
    addTearDown(enrollment.dispose);
    enrollment.bindOwner('owner');
    await enrollment.disable();
    expect(held?.retired(), isTrue);
    expect(runtime.visibleCodes.map((code) => code.entryId), ['shared']);
    expect(enrollment.enabled, isFalse);
    expect(
      enrollment.message,
      'Offline codes are off. Key cleanup is still pending.',
    );
    finish.complete();
    await pending;
    expect(runtime.visibleCodes.map((code) => code.entryId), ['shared']);
    expect(
      await runtime.localBatch(
        const ['entry'],
        windowSeconds: 30,
        fromSeconds: 0,
      ),
      isNull,
    );
  });
  test('local batch body fails closed when the store locks', () async {
    await open(fresh: true);
    runtime.publishAuthenticated(saved());
    custody.locked = true;
    expect(
      await runtime.localBatchBody(
        const ['entry'],
        windowSeconds: 60,
        fromSeconds: 0,
      ),
      isNull,
    );
  });
}
