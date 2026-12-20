import 'dart:io';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_workspace_admission.dart';
import 'package:otpanda_client/native/native_workspace_coordinator.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/offline_totp/secret_store.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/read_workspace_controller.dart';

import '../offline_totp/fake_seed_custody.dart';
import '../product_shell_test.dart' show FakeTransport, routes, ok;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'warm normal authority is revoked independently of a retirement callback',
    () async {
      final dir = Directory.systemTemp.createTempSync();
      addTearDown(() => dir.deleteSync(recursive: true));
      final keys = FakeSecretStore(), custody = FakeSeedCustody();
      final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
      const channel = MethodChannel('test/warm-native-retirement');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final native = {
        'owner': 'owner',
        'install': 'I' * 43,
        'epoch': 0,
        'namespace': 'fixture',
        'path': '${dir.path}/db',
      };
      var discovered = true;
      messenger.setMockMethodCallHandler(
        channel,
        (m) async => switch (m.method) {
          'admit' => {'scope': native, 'createAllowed': true},
          'confirm' => {'scope': native},
          'discover' => {
            'status': discovered ? 'ready' : 'unavailable',
            'scope': discovered ? native : null,
            'reason': discovered ? null : 'UNAVAILABLE',
            'createAllowed': false,
          },
          _ => throw StateError('Unexpected method'),
        },
      );
      final c = NativeWorkspaceCoordinator(
        admission: NativeWorkspaceAdmission(channel: channel),
        custody: custody,
        keys: keys,
        runtime: runtime,
        locallyUnlocked: () => true,
      );
      final serverRoutes = routes(
        entries: const [
          {
            'entry_id': 'server',
            'service_name': 'Authenticated',
            'capabilities': {'manage': true},
          },
        ],
      )..['/v1/manage/session'] = ok({'ownerId': 'owner', 'expiresAt': 120000});
      final transport = FakeTransport(serverRoutes)..state = 'session-paused';
      final loaded = ReadWorkspaceController(
        bridge: transport,
        clock: () => 59000,
      );
      final next = ReadWorkspaceController(
        bridge: transport,
        clock: () => 59000,
        initialCodesFrequency: c.initialCodesFrequency,
      );
      final hydrated = Completer<void>();
      loaded.addListener(() {
        if (loaded.locallyHydrated && !hydrated.isCompleted) {
          hydrated.complete();
        }
      });
      try {
        await c.admitAuthenticated('owner');
        runtime.publishAuthenticated(
          NativeWorkspaceSnapshot(
            ownerId: 'owner',
            installId: 'I' * 43,
            epoch: 0,
            savedAtMs: 59000,
            entries: const [
              ManagedEntry('cached', 'Old locally cached entry', 'local', true),
            ],
            codes: [
              ReceivedCode.fromJson({
                'entryId': 'cached',
                'code': '123456',
                'receivedAt': 58000,
                'expiresAt': 61000,
              }),
            ],
            sources: const [PrivateSource('source', 'sms', 'Cached source')],
            unassigned: [
              UnassignedCode.fromJson({
                'sourceId': 'source',
                'eventId': 'event',
                'code': 'ABCDE',
                'receivedAt': 58000,
                'expiresAt': 61000,
              }),
            ],
          ),
        );
        c.bind(loaded);
        await hydrated.future.timeout(const Duration(seconds: 3));
        expect(loaded.store.entries.single.id, 'cached');
        expect(loaded.store.visibleCodes(59000).single.value, '123456');
        expect(loaded.store.visibleUnassigned(59000).single.value, 'ABCDE');
        final scope = c.scope!;
        expect(
          await c.verifyMountedAuthority(scope, permitRetiredUpload: false),
          isTrue,
        );
        expect(runtime.canPresentOrEdit, isTrue);
        discovered = false;
        expect(
          await c.verifyMountedAuthority(scope, permitRetiredUpload: true),
          isFalse,
        );
        expect(runtime.canPresentOrEdit, isFalse);
        expect(runtime.syncStore, isNull);
        expect(
          c.scope,
          same(scope),
          reason: 'the native check alone fenced the still-mounted old scope',
        );
        expect(c.hasLocalView, isFalse);
        expect(loaded.locallyHydrated, isFalse);
        expect(loaded.hasLoaded, isFalse);
        expect(loaded.store.entries, isEmpty);
        expect(loaded.store.visibleCodes(59000), isEmpty);
        expect(loaded.store.visibleUnassigned(59000), isEmpty);
        expect(loaded.store.sources, isEmpty);
        c.bind(next);
        await Future<void>.delayed(Duration.zero);
        expect(next.signedIn, isTrue);
        expect(next.locallyHydrated, isFalse);
        expect(next.store.entries, isEmpty);
        transport.state = 'restored';
        await next.refresh();
        expect(next.hasLoaded, isTrue);
        expect(next.locallyHydrated, isFalse);
        expect(next.store.ownerId, 'owner');
        expect(next.store.entries.single.id, 'server');
        expect(
          await c.verifyMountedAuthority(scope, permitRetiredUpload: false),
          isFalse,
        );
        expect(
          next.hasLoaded,
          isTrue,
          reason: 'fresh authenticated projection is independent',
        );
        expect(next.store.entries.single.id, 'server');
        discovered = true;
        runtime.setEraseCheck('owner', 0);
        expect(
          await c.verifyMountedAuthority(scope, permitRetiredUpload: false),
          isTrue,
        );
        expect(
          runtime.syncStore,
          isNull,
          reason: 'an independent manual erase check must stay fenced',
        );
        runtime.setEraseCheck('owner', null);
        expect(runtime.canPresentOrEdit, isTrue);
        next.acceptAuthenticatedCodesFrequency(
          'owner',
          [
            {'entryId': 'server', 'score': 7},
            {'entryId': 'not-in-the-verified-list', 'score': 11},
          ],
          requestedScope: next.codesFrequencyScope,
          requestedLoad: next.codesFrequencyLoad,
        );
        expect((await c.initialCodesFrequency('owner'))?.scores, {'server': 7});
        expect(await c.initialCodesFrequency('other'), isNull);
        c.lock();
        expect(await c.initialCodesFrequency('owner'), isNull);
        await c.discover();
        expect((await c.initialCodesFrequency('owner'))?.scores, {
          'server': 7,
        }, reason: 'exact workspace reopen reads the authenticated saved rank');
      } finally {
        c.dispose();
        loaded.dispose();
        next.dispose();
        runtime.dispose();
        messenger.setMockMethodCallHandler(channel, null);
      }
    },
  );
  test(
    'automatic proof cannot be parsed as a manual choice or changed scope',
    () async {
      const channel = MethodChannel('test/automatic-recovery-proof');
      final broker =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final scope = {
        'owner': 'owner',
        'install': 'I' * 43,
        'epoch': 3,
        'namespace': 'fixture',
        'path': '/fixture/workspace',
      };
      final session = 'b' * 64;
      Map<String, Object?>? reply;
      broker.setMockMethodCallHandler(channel, (_) async => reply);
      addTearDown(() => broker.setMockMethodCallHandler(channel, null));
      final admission = NativeWorkspaceAdmission(channel: channel);
      expect(await admission.automaticRecovery('owner', session), isNull);
      reply = {'scope': scope, 'reason': 'key_lost'};
      final proof = (await admission.automaticRecovery('owner', session))!;
      expect(proof.reason, AutomaticWorkspaceReason.keyLost);
      expect(proof.scope.epoch, 3);
      await expectLater(
        admission.prepareAutomaticRecovery('owner', 5, session),
        throwsStateError,
      );
      expect(
        (await admission.prepareAutomaticRecovery('owner', 4, session))?.reason,
        AutomaticWorkspaceReason.keyLost,
      );
      reply = {'scope': scope, 'reason': 'keep'};
      await expectLater(
        admission.automaticRecovery('owner', session),
        throwsStateError,
      );
      reply = {
        'scope': {...scope, 'epoch': 4, 'path': '/fixture/other'},
      };
      await expectLater(
        admission.finishAutomaticRecovery(proof, 4, session),
        throwsStateError,
      );
      reply = {
        'scope': {...scope, 'epoch': 4},
      };
      expect(
        (await admission.finishAutomaticRecovery(proof, 4, session)).epoch,
        4,
      );
    },
  );
  test('first admission seeds only the exact rank', () async {
    const owner = 'rank-owner';
    final dir = Directory.systemTemp.createTempSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
    const channel = MethodChannel('test/rank-bootstrap');
    final scope = {
      'owner': owner,
      'install': 'I' * 43,
      'epoch': 0,
      'namespace': 'rank',
      'path': '${dir.path}/db',
    };
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (m) async => switch (m.method) {
        'admit' => {'scope': scope, 'createAllowed': true},
        'confirm' => {'scope': scope},
        'discover' => {
          'status': 'ready',
          'scope': scope,
          'reason': null,
          'createAllowed': false,
        },
        _ => throw StateError('Unexpected method'),
      },
    );
    final c = NativeWorkspaceCoordinator(
      admission: NativeWorkspaceAdmission(channel: channel),
      custody: FakeSeedCustody(),
      keys: FakeSecretStore(),
      runtime: runtime,
      locallyUnlocked: () => true,
    );
    final transport = FakeTransport(
      routes(
        entries: const [
          {
            'entry_id': 'entry',
            'service_name': 'Fixture',
            'capabilities': {'manage': true},
          },
        ],
      )..['/v1/manage/session'] = ok({'ownerId': owner, 'expiresAt': 120000}),
    );
    final codes = ReadWorkspaceController(
      bridge: transport,
      clock: () => 59000,
      initialCodesFrequency: c.initialCodesFrequency,
    );
    try {
      c.bind(codes);
      await codes.refresh();
      expect(codes.codesFrequencyScope, isNull);
      final detachedLoad = codes.codesFrequencyLoad;
      codes.acceptAuthenticatedCodesFrequency(
        owner,
        [
          {'entryId': 'entry', 'score': 9},
        ],
        requestedScope: null,
        requestedLoad: codes.codesFrequencyLoad,
      );
      final displayed = codes.codesFrequency;
      expect(displayed, {'entry': 9});
      final subsequent = <Map<String, double>?>[];
      codes.addListener(() => subsequent.add(codes.codesFrequency));
      await c.admitAuthenticated(owner);
      expect(codes.codesFrequencyScope?.epoch, 0);
      expect(codes.codesFrequency, same(displayed));
      expect(
        subsequent,
        isNot(contains(null)),
        reason: 'no fallback-order frame on equivalent bootstrap',
      );
      expect(codes.persistableCodesFrequency, isNull);
      expect(runtime.readCodesFrequency(owner), isNull);
      void deliver(int score, {bool detached = false}) {
        codes.acceptAuthenticatedCodesFrequency(
          owner,
          [
            {'entryId': 'entry', 'score': score},
          ],
          requestedScope: detached ? null : codes.codesFrequencyScope,
          requestedLoad: detached ? detachedLoad : codes.codesFrequencyLoad,
        );
      }

      deliver(13, detached: true);
      expect(
        runtime.readCodesFrequency(owner),
        isNull,
        reason: 'never persist any detached response',
      );
      deliver(21);
      expect(codes.codesFrequency, same(displayed));
      expect(codes.persistableCodesFrequency, {'entry': 21});
      expect(runtime.readCodesFrequency(owner), {'entry': 21});
      deliver(42);
      expect(runtime.readCodesFrequency(owner), {
        'entry': 21,
      }, reason: 'only the first independently scoped response seeds cache');
      expect(
        subsequent,
        everyElement(same(displayed)),
        reason: 'no repaint changes order in the open view',
      );
      final reopened = ReadWorkspaceController(
        bridge: transport,
        clock: () => 59000,
        initialCodesFrequency: c.initialCodesFrequency,
      );
      try {
        c.bind(reopened);
        final paint = <Map<String, double>?>[];
        reopened.addListener(() {
          if (reopened.store.entries.isNotEmpty) {
            paint.add(reopened.codesFrequency);
          }
        });
        await reopened.refresh();
        expect(paint, isNotEmpty);
        expect(paint.first, {'entry': 21});
      } finally {
        c.unbind(reopened);
        reopened.dispose();
      }
    } finally {
      c.dispose();
      codes.dispose();
      runtime.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  test('verified re-ON resumes an interrupted epoch write without reprovisioning the retained queue', () async {
    const owner = 'owner';
    final dir = Directory.systemTemp.createTempSync('workspace-rollover-');
    final keys = FakeSecretStore(), custody = FakeSeedCustody();
    var now = 59000;
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => now);
    final install = 'A' * 43, sessionId = 'b' * 64;
    final scope = {
      'owner': owner,
      'install': install,
      'epoch': 0,
      'namespace': 'workspace',
      'path': '${dir.path}/db',
    };
    var published = 0,
        failPublish = true,
        create = true,
        current = true,
        unlocked = true;
    const channel = MethodChannel('test/rollover');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      final visible = {...scope, 'epoch': published};
      switch (call.method) {
        case 'admit':
          final reply = {'scope': visible, 'createAllowed': create};
          create = false;
          return reply;
        case 'confirm':
          return {'scope': visible};
        case 'discover':
          return {
            'status': 'ready',
            'scope': visible,
            'reason': null,
            'createAllowed': false,
          };
        case 'retiredForUpload':
          expect(args, {'owner': owner, 'sessionId': sessionId});
          return {'scope': scope, 'queue': 'keep'};
        case 'prepareRollover':
          expect(args, {'owner': owner, 'next': 1, 'sessionId': sessionId});
          return published == 0 ? {'scope': scope, 'queue': 'keep'} : null;
        case 'finishRollover':
          expect(args, {
            'owner': owner,
            'previous': 0,
            'next': 1,
            'sessionId': sessionId,
          });
          if (failPublish) throw PlatformException(code: 'native-ack-lost');
          published = 1;
          return {
            'scope': {...scope, 'epoch': 1},
          };
      }
      throw StateError('Unexpected call');
    });
    final c = NativeWorkspaceCoordinator(
      admission: NativeWorkspaceAdmission(channel: channel),
      custody: custody,
      keys: keys,
      runtime: runtime,
      locallyUnlocked: () => unlocked,
    );
    NativeWorkspaceSnapshot live(int epoch) => NativeWorkspaceSnapshot(
      ownerId: owner,
      installId: install,
      epoch: epoch,
      savedAtMs: 59000,
      entries: const [ManagedEntry('server-entry', 'Service', '', true, true)],
      codes: const [],
      sources: const [],
      unassigned: const [],
    );
    final transport = FakeTransport(
      routes(
        entries: const [
          {
            'entry_id': 'server-entry',
            'service_name': 'Service',
            'capabilities': {'manage': true},
          },
        ],
      )..['/v1/manage/session'] = ok({'ownerId': owner, 'expiresAt': 240000}),
    );
    final codes = ReadWorkspaceController(
      bridge: transport,
      clock: () => now,
      initialCodesFrequency: c.initialCodesFrequency,
    );
    try {
      await c.admitAuthenticated(owner);
      runtime.publishAuthenticated(live(0));
      await codes.refresh();
      c.bind(codes);
      final predecessor = codes.codesFrequencyScope;
      final oldLoad = codes.codesFrequencyLoad;
      expect(predecessor?.epoch, 0);
      codes.acceptAuthenticatedCodesFrequency(
        owner,
        [
          {'entryId': 'server-entry', 'score': 17},
        ],
        requestedScope: predecessor,
        requestedLoad: oldLoad,
      );
      expect(runtime.readCodesFrequency(owner), {'server-entry': 17});
      expect(codes.codesFrequency, {'server-entry': 17});
      codes.suspend(preserve: true);
      expect(
        await runtime.addKeysOffline([
          OtpAccount(
            issuer: 'Synthetic',
            accountName: 'pending',
            secret: Uint8List.fromList(List.filled(20, 9)),
          ),
        ]),
        isTrue,
      );
      final oldPending = runtime.pendingAddIds.single;
      await custody.clearOwner(owner, epoch: 0);
      await c.openRetiredForUpload(owner, sessionId, () => current);
      expect(c.hasLocalView, isFalse);
      expect(runtime.pendingAddIds, {oldPending});
      expect(
        await runtime.localBatchBody(
          [oldPending],
          windowSeconds: 20,
          fromSeconds: 0,
        ),
        isNull,
      );
      await custody.enableOwner(owner, epoch: 1);
      await expectLater(
        c.rolloverAuthenticated(owner, sessionId, () => current),
        throwsA(isA<PlatformException>()),
      );
      expect(published, 0);
      expect(c.hasLocalView, isFalse);
      current = false;
      expect(
        await c.rolloverAuthenticated(owner, sessionId, () => current),
        isFalse,
      );
      current = true;
      failPublish = false;
      expect(
        await c.rolloverAuthenticated(owner, sessionId, () => current),
        isTrue,
      );
      expect(c.scope?.epoch, 1);
      expect(
        runtime.snapshot,
        isNull,
        reason: 'old snapshot must never hydrate the successor',
      );
      expect(runtime.pendingAddIds, {oldPending});
      expect(codes.codesFrequencyScope?.epoch, 1);
      expect(
        codes.codesFrequency,
        isNull,
        reason: 'the same open controller cannot hold the predecessor rank',
      );
      // Reopening the successor after a real lock resets the save memo. A new
      // authenticated snapshot must not write the old in-memory rank back.
      c.lock();
      await c.discover();
      expect(c.scope?.epoch, 1);
      expect(codes.codesFrequency, isNull);
      now += 30000;
      codes.resume();
      await codes.refresh();
      expect(runtime.snapshot?.epoch, 1);
      expect(runtime.readCodesFrequency(owner), isNull);
      codes.acceptAuthenticatedCodesFrequency(
        owner,
        [
          {'entryId': 'server-entry', 'score': 99},
        ],
        requestedScope: predecessor,
        requestedLoad: oldLoad,
      );
      expect(
        codes.codesFrequency,
        isNull,
        reason: 'late predecessor network result cannot claim successor latch',
      );
      expect(runtime.readCodesFrequency(owner), isNull);
      codes.acceptAuthenticatedCodesFrequency(
        owner,
        [
          {'entryId': 'server-entry', 'score': 23},
        ],
        requestedScope: codes.codesFrequencyScope,
        requestedLoad: codes.codesFrequencyLoad,
      );
      expect(codes.codesFrequency, {'server-entry': 23});
      expect(runtime.readCodesFrequency(owner), {'server-entry': 23});
      await runtime.restorePendingCustody();
      expect(
        (await custody.readCatalog(owner)).entries,
        isEmpty,
        reason: 'the old queued key stays upload-only',
      );
      expect(
        await runtime.localBatchBody(
          [oldPending],
          windowSeconds: 20,
          fromSeconds: 0,
        ),
        isNull,
      );
      await custody.provision(
        ownerId: owner,
        entryId: 'server-entry',
        seedVersion: 1,
        algorithm: OtpAlgorithm.sha1,
        digits: 6,
        period: 30,
        seed: Uint8List.fromList(List.filled(20, 8)),
        epoch: 1,
      );
      await runtime.refreshLocalCodes();
      final batch = await runtime.localBatchBody(
        ['server-entry', oldPending],
        windowSeconds: 20,
        fromSeconds: 0,
      );
      expect(batch, isNotNull);
      current = false; // Same unlocked successor loses its server session.
      expect(runtime.snapshot?.epoch, 1);
      expect(await c.offlineReady(owner), isTrue);
      expect(
        await runtime.localBatchBody(
          ['server-entry', oldPending],
          windowSeconds: 20,
          fromSeconds: 0,
        ),
        batch,
        reason: 'the fresh code works warm-offline without reopening',
      );
      unlocked = false;
      expect(runtime.snapshot, isNull);
      expect(await c.offlineReady(owner), isFalse);
      expect(
        await runtime.localBatchBody(
          ['server-entry'],
          windowSeconds: 20,
          fromSeconds: 0,
        ),
        isNull,
        reason: 'network independence does not bypass local unlock',
      );

      expect((await custody.readCatalog(owner)).entries.map((e) => e.entryId), [
        'server-entry',
      ]);
    } finally {
      c.dispose();
      codes.dispose();
      runtime.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      dir.deleteSync(recursive: true);
    }
  });
  test('authenticated admission creates once, confirms, cold discovers independently and logout invalidates', () async {
    final dir = Directory.systemTemp.createTempSync('workspace-coordinator-');
    final keys = FakeSecretStore(), custody = FakeSeedCustody();
    var now = 59000;
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => now);
    final scope = {
      'owner': 'owner',
      'install': 'A' * 43,
      'epoch': 0,
      'namespace': 'workspace',
      'path': '${dir.path}/db',
    };
    var ready = false, active = false, unlocked = true, creates = 0;
    Completer<void>? discoveryGate;
    var openings = 0;
    runtime.addListener(() {
      if (runtime.phase == NativeOfflineWorkspacePhase.opening) openings++;
    });
    const channel = MethodChannel('test/admission');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'admit':
              creates++;
              active = true;
              return {'scope': scope, 'createAllowed': creates == 1};
            case 'confirm':
              ready = true;
              return {'scope': scope};
            case 'discover':
              await discoveryGate?.future;
              return {
                'status': active && ready ? 'ready' : 'absent',
                'scope': active && ready ? scope : null,
                'reason': null,
                'createAllowed': false,
              };
            case 'invalidate':
              active = false;
              return {'invalidated': true};
          }
          throw StateError('unexpected method');
        });
    final c = NativeWorkspaceCoordinator(
      admission: NativeWorkspaceAdmission(channel: channel),
      custody: custody,
      keys: keys,
      runtime: runtime,
      locallyUnlocked: () => unlocked,
    );
    try {
      await c.admitAuthenticated('owner');
      expect(ready, true);
      expect(creates, 1);
      await custody.provision(
        ownerId: 'owner',
        entryId: 'entry',
        seedVersion: 1,
        algorithm: OtpAlgorithm.sha1,
        digits: 8,
        period: 30,
        seed: Uint8List.fromList(List<int>.generate(20, (i) => i + 1)),
        epoch: 0,
      );
      Future<({int start, String value})?> localBatch() async {
        final body = await runtime.localBatchBody(
          const ['entry'],
          windowSeconds: 30,
          fromSeconds: 0,
        );
        if (body == null) return null;
        final doc = jsonDecode(body) as Map<String, dynamic>;
        final entry = (doc['entries'] as List).single as Map<String, dynamic>;
        return (
          start: entry['validFrom'] as int,
          value: (entry['codes'] as List).first as String,
        );
      }

      runtime.publishAuthenticated(
        NativeWorkspaceSnapshot(
          ownerId: 'owner',
          installId: 'A' * 43,
          epoch: 0,
          savedAtMs: 59000,
          entries: [
            const ManagedEntry('entry', 'Saved service', 'me', true, true),
          ],
          codes: [],
          sources: [],
          unassigned: [],
        ),
      );
      final before = (await localBatch())!;
      expect(before.start, 30);
      final began = Completer<void>(), finish = Completer<void>();
      custody.afterGenerate = () async {
        began.complete();
        await finish.future;
      };
      final pending = localBatch();
      await began.future;
      unlocked = false;
      c.localLockChanged();
      expect(runtime.snapshot, isNull);
      expect(await localBatch(), isNull);
      finish.complete();
      expect(
        await pending,
        isNull,
        reason: 'a response from before lock must be discarded',
      );
      custody.afterGenerate = null;
      now += 90000;
      unlocked = true;
      // Root lifecycle and local-unlock callbacks can ask to discover in
      // the same unlocked generation. Wait for both queued operations.
      c.localLockChanged();
      await c.discover();
      expect(openings, 2); // Initial admission and one reopen.
      expect(c.hasLocalView, true);
      final after = (await localBatch())!;
      expect(after.start, 120);
      expect(after.value, isNot(before.value));
      unlocked = false;
      c.localLockChanged();
      expect(c.hasLocalView, false);
      unlocked = true;
      await c.discover();
      expect(openings, 3); // A new unlock must still reopen.
      expect(runtime.snapshot!.entries.single.service, 'Saved service');
      expect(creates, 1);
      unlocked = false;
      c.localLockChanged();
      unlocked = true;
      discoveryGate = Completer<void>();
      final reopen = c.discover();
      var reads = 0;
      final waitingBatch = c.localCodesAfterReopen(() async {
        reads++;
        return 'unexpected';
      });
      unlocked = false;
      c.localLockChanged();
      discoveryGate.complete();
      await reopen;
      expect(await waitingBatch, isNull);
      expect(reads, 0);
      await c.invalidate();
      expect(active, false);
      await c.discover();
      expect(c.hasLocalView, false);
    } finally {
      c.dispose();
      runtime.dispose();
      dir.deleteSync(recursive: true);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    }
  });
  for (final deleteDb in [false, true]) {
    test(
      'one-shot bootstrap retry refuses replacement: delete DB $deleteDb',
      () async {
        final dir = Directory.systemTemp.createTempSync('admission-oneshot-');
        final keys = FakeSecretStore(), custody = FakeSeedCustody();
        final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
        final scope = {
          'owner': 'owner',
          'install': 'A' * 43,
          'epoch': 0,
          'namespace': 'workspace',
          'path': '${dir.path}/db',
        };
        var grants = 0, confirmations = 0;
        const channel = MethodChannel('test/admission-oneshot');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'admit') {
                return {'scope': scope, 'createAllowed': grants++ == 0};
              }
              if (call.method == 'confirm') {
                confirmations++;
                throw PlatformException(code: 'UNAVAILABLE');
              }
              throw StateError('unexpected');
            });
        final c = NativeWorkspaceCoordinator(
          admission: NativeWorkspaceAdmission(channel: channel),
          custody: custody,
          keys: keys,
          runtime: runtime,
          locallyUnlocked: () => true,
        );
        try {
          await c.admitAuthenticated('owner');
          expect(confirmations, 1);
          c.lock();
          if (deleteDb) {
            File('${dir.path}/db').deleteSync();
          } else {
            await keys.delete('workspace');
          }
          await c.admitAuthenticated('owner');
          expect(c.hasLocalView, false);
          expect(c.unavailable, true);
          expect(confirmations, 1);
        } finally {
          c.dispose();
          runtime.dispose();
          dir.deleteSync(recursive: true);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
        }
      },
    );
  }
  test(
    'logout invalidates a native admit whose reply is still in flight',
    () async {
      final reply = Completer<Object?>(), entered = Completer<void>();
      final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
      var invalidations = 0;
      const channel = MethodChannel('test/admission-flight');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'admit') {
              entered.complete();
              return reply.future;
            }
            if (call.method == 'invalidate') {
              invalidations++;
              return {'invalidated': true};
            }
            throw StateError('unexpected');
          });
      final c = NativeWorkspaceCoordinator(
        admission: NativeWorkspaceAdmission(channel: channel),
        custody: FakeSeedCustody(),
        keys: FakeSecretStore(),
        runtime: runtime,
        locallyUnlocked: () => true,
      );
      final pending = c.admitAuthenticated('owner');
      await entered.future;
      final logout = c.invalidate();
      reply.complete({
        'scope': {
          'owner': 'owner',
          'install': 'A' * 43,
          'epoch': 0,
          'namespace': 'workspace',
          'path': '/never-open',
        },
        'createAllowed': true,
      });
      await pending;
      await logout;
      expect(invalidations, 1);
      expect(c.hasLocalView, false);
      c.dispose();
      runtime.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    },
  );
  test('native admission stops after a delayed reply when authentication retires without coordinator invalidation', () async {
    final reply = Completer<Object?>(), entered = Completer<void>();
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
    const channel = MethodChannel('test/admission-auth-flight');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method != 'admit') throw StateError('unexpected');
      entered.complete();
      return reply.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final c = NativeWorkspaceCoordinator(
      admission: NativeWorkspaceAdmission(channel: channel),
      custody: FakeSeedCustody(),
      keys: FakeSecretStore(),
      runtime: runtime,
      locallyUnlocked: () => true,
    );
    addTearDown(() {
      c.dispose();
      runtime.dispose();
    });
    var authenticated = true;
    final pending = c.admitAuthenticated(
      'owner',
      authenticated: () => authenticated,
    );
    await entered.future;
    authenticated = false;
    reply.complete({
      'scope': {
        'owner': 'owner',
        'install': 'A' * 43,
        'epoch': 0,
        'namespace': 'workspace',
        'path': '/never-open',
      },
      'createAllowed': true,
    });
    await pending;
    expect(calls, ['admit']);
    expect(c.hasLocalView, false);
    expect(runtime.snapshot, isNull);
  });
  test('confirmed logout closes only the captured SQLCipher mount without invalidating native proof', () async {
    final dir = Directory.systemTemp.createTempSync('logout-close-fixture-');
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
    const channel = MethodChannel('test/logout-close-fixture');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final install = 'A' * 43;
    final native = {
      'owner': 'owner',
      'install': install,
      'epoch': 0,
      'namespace': 'workspace',
      'path': '${dir.path}/db',
    };
    var creates = 0, invalidates = 0;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => switch (call.method) {
        'admit' => {'scope': native, 'createAllowed': ++creates == 1},
        'confirm' => {'scope': native},
        'discover' => {
          'status': 'ready',
          'scope': native,
          'reason': null,
          'createAllowed': false,
        },
        'invalidate' => {'invalidated': ++invalidates > 0},
        _ => throw StateError('unexpected method'),
      },
    );
    final c = NativeWorkspaceCoordinator(
      admission: NativeWorkspaceAdmission(channel: channel),
      custody: FakeSeedCustody(),
      keys: FakeSecretStore(),
      runtime: runtime,
      locallyUnlocked: () => true,
    );
    final expected = (
      owner: 'owner',
      install: install,
      device: 'device',
      epoch: 0,
      incarnation: 'old-fixture',
      renewalFingerprint: 'a' * 64,
      seedKeyId: null as String?,
    );
    try {
      await c.admitAuthenticated('owner');
      final old = c.captureLogoutWriter(expected)!;
      expect(
        await c.closeConfirmedLogoutWriter(
          old,
          verifyProtectedDenial: () async => false,
          drainExactWriters: () async => true,
        ),
        isFalse,
      );
      expect(runtime.phase, NativeOfflineWorkspacePhase.ready);
      c.lock();
      await c.discover();
      expect(
        await c.closeConfirmedLogoutWriter(
          old,
          verifyProtectedDenial: () async => true,
          drainExactWriters: () async => true,
        ),
        isFalse,
      );
      expect(runtime.phase, NativeOfflineWorkspacePhase.ready);
      final current = c.captureLogoutWriter(expected)!;
      expect(
        await c.closeConfirmedLogoutWriter(
          current,
          verifyProtectedDenial: () async => true,
          drainExactWriters: () async => false,
        ),
        isFalse,
      );
      expect(runtime.phase, NativeOfflineWorkspacePhase.ready);
      expect(
        await c.closeConfirmedLogoutWriter(
          current,
          verifyProtectedDenial: () async => true,
          drainExactWriters: () async => true,
        ),
        isTrue,
      );
      expect(runtime.phase, NativeOfflineWorkspacePhase.locked);
      expect(runtime.syncStore, isNull);
      expect(invalidates, 0, reason: 'preserve native ownership evidence');
    } finally {
      c.dispose();
      runtime.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      dir.deleteSync(recursive: true);
    }
  });

  test('logout waits for an import provision outside the sync mount', () async {
    final dir = Directory.systemTemp.createTempSync('logout-held-import-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
    addTearDown(runtime.dispose);
    const channel = MethodChannel('test/logout-held-import');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final install = 'A' * 43;
    final native = {
      'owner': 'owner',
      'install': install,
      'epoch': 0,
      'namespace': 'workspace',
      'path': '${dir.path}/db',
    };
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => switch (call.method) {
        'admit' => {'scope': native, 'createAllowed': true},
        'confirm' => {'scope': native},
        _ => throw StateError('Unexpected method'),
      },
    );
    final custody = FakeSeedCustody();
    final c = NativeWorkspaceCoordinator(
      admission: NativeWorkspaceAdmission(channel: channel),
      custody: custody,
      keys: FakeSecretStore(),
      runtime: runtime,
      locallyUnlocked: () => true,
    );
    addTearDown(c.dispose);
    final entered = Completer<void>(), release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    custody.afterProvision = () async {
      entered.complete();
      await release.future;
    };
    await c.admitAuthenticated('owner');
    runtime.publishAuthenticated(
      NativeWorkspaceSnapshot(
        ownerId: 'owner',
        installId: install,
        epoch: 0,
        savedAtMs: 59000,
        entries: const [],
        codes: const [],
        sources: const [],
        unassigned: const [],
      ),
    );
    final account = OtpAccount(
      issuer: 'Synthetic',
      accountName: 'test',
      secret: Uint8List.fromList(List.filled(20, 9)),
    );
    final inFlight = runtime.addKeysOffline([account]);
    await entered.future;
    final expected = (
      owner: 'owner',
      install: install,
      device: 'device',
      epoch: 0,
      incarnation: 'old-fixture',
      renewalFingerprint: 'a' * 64,
      seedKeyId: null as String?,
    );
    final writer = c.captureLogoutWriter(expected)!;
    Future<bool> close(Duration timeout) => c.closeConfirmedLogoutWriter(
      writer,
      verifyProtectedDenial: () async => true,
      drainExactWriters: () async => true,
      runtimeDrainTimeout: timeout,
    );
    expect(await close(const Duration(milliseconds: 15)), isFalse);
    expect(File('${dir.path}/db').existsSync(), isTrue);
    expect(runtime.phase, NativeOfflineWorkspacePhase.ready);
    expect(await runtime.addKeysOffline([account]), isFalse);
    release.complete();
    await inFlight;
    expect(await close(const Duration(seconds: 2)), isTrue);
    expect(runtime.phase, NativeOfflineWorkspacePhase.locked);
  });

  test(
    'discovery rejects forged create authority and malformed scope',
    () async {
      const channel = MethodChannel('test/admission-reject');
      final adapter = NativeWorkspaceAdmission(channel: channel);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            channel,
            (_) async => {
              'status': 'ready',
              'scope': {},
              'reason': null,
              'createAllowed': true,
            },
          );
      await expectLater(adapter.discover(), throwsFormatException);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    },
  );
}
