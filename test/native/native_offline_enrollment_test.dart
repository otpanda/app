import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_offline_enrollment.dart';
import 'package:otpanda_client/offline_totp/seed_enrollment_coordinator.dart';
import 'package:otpanda_client/offline_totp/seed_sync_channel.dart';

import '../offline_totp/fake_seed_custody.dart';
import '../offline_totp/seed_enrollment_coordinator_test.dart'
    show FakeNative, FakeApi, FakePasskey;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('otpanda.seedSync.linkSessionTest');
  const journalKey = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  Uint8List point() => Uint8List.fromList([4, ...List.filled(64, 1)]);
  Map<String, Object?> journal(String phase) => {
    'keyId': journalKey,
    'publicKey': point(),
    'installId': 'i' * 22,
    'generation': 0,
    'phase': phase,
    'actionDigest': phase == 'prepared' ? null : 'a' * 64,
  };
  void mockJournal(Map<String, Object?>? value) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'syncEnrollmentJournal') return value;
          return null;
        });
  }

  NativeOfflineEnrollment makeLinked(FakeApi api, {bool current = true}) =>
      NativeOfflineEnrollment(
        enrollment: SeedEnrollmentCoordinator(
          native: FakeNative(),
          api: api,
          passkey: FakePasskey(),
          isCurrent: (_) async => current,
        ),
        custody: FakeSeedCustody(),
        sync: SeedSyncChannel(channel),
        isCurrent: (_) async => current,
        installId: () async => 'I' * 43,
      )..bindOwner('owner');

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test(
    'linkSession spends the grant against the journal key only when confirmed',
    () async {
      final api = FakeApi();
      mockJournal(journal('confirmed'));
      final c = makeLinked(api);
      await c.refresh();
      expect(c.confirmed, isTrue);
      expect(
        await c.linkSession(grant: const SeedEnrollGrant('grant', 'secret')),
        isTrue,
      );
      expect(api.calls, ['linkSessionWithGrant']);
      expect(api.linkedKey, journalKey);
      api.linkOk = false;
      expect(
        await c.linkSession(grant: const SeedEnrollGrant('grant', 'secret')),
        isFalse,
      );
      c.dispose();
    },
  );

  test(
    'linkSession without a confirmed journal never calls the server',
    () async {
      final api = FakeApi();
      mockJournal(journal('prepared'));
      final c = makeLinked(api);
      await c.refresh();
      expect(c.confirmed, isFalse);
      expect(
        await c.linkSession(grant: const SeedEnrollGrant('grant', 'secret')),
        isFalse,
      );
      mockJournal(null);
      final fresh = makeLinked(api);
      await fresh.refresh();
      expect(fresh.confirmed, isFalse);
      expect(
        await fresh.linkSession(
          grant: const SeedEnrollGrant('grant', 'secret'),
        ),
        isFalse,
      );
      expect(api.calls, isEmpty);
      c.dispose();
      fresh.dispose();
    },
  );

  test(
    'setup is explicit, confirmation does not claim downloaded codes',
    () async {
      final native = FakeNative(), api = FakeApi(), passkey = FakePasskey();
      var current = true;
      final c = NativeOfflineEnrollment(
        enrollment: SeedEnrollmentCoordinator(
          native: native,
          api: api,
          passkey: passkey,
          isCurrent: (_) async => current,
        ),
        custody: FakeSeedCustody(),
        sync: SeedSyncChannel(const MethodChannel('unused')),
        isCurrent: (_) async => current,
        installId: () async => 'I' * 43,
      );
      c.bindOwner('owner');
      expect(api.calls, isEmpty);
      expect(native.calls, isEmpty);
      await c.setUp();
      expect(c.confirmed, true);
      expect(
        c.message,
        isNull,
        reason: 'no success prose: the switch shows On once codes work',
      );
      current = false;
      final count = api.calls.length;
      await c.setUp();
      expect(api.calls.length, count);
      c.dispose();
    },
  );
  test(
    'fresh logout setup gates staging to an explicit confirmed enrollment',
    () async {
      final api = FakeApi(), native = FakeNative(), custody = FakeSeedCustody();
      await custody.clearOwner('owner', epoch: 0);
      var prepared = 0, staged = 0;
      final c = NativeOfflineEnrollment(
        enrollment: SeedEnrollmentCoordinator(
          native: native,
          api: api,
          passkey: FakePasskey(),
          isCurrent: (_) async => true,
        ),
        custody: custody,
        sync: SeedSyncChannel(channel),
        isCurrent: (_) async => true,
        installId: () async => 'I' * 43,
        allowManualEnable: (_, _) => false,
        prepareExplicitLogoutSuccessor: (owner, epoch) async {
          expect((owner, epoch), ('owner', 1));
          prepared++;
          return () async {
            expect(api.calls, contains('stepUpBegin'));
            expect(native.calls, contains('confirm'));
            staged++;
            return true;
          };
        },
      )..bindOwner('owner');
      addTearDown(c.dispose);
      await c.setUp(grant: const SeedEnrollGrant('grant', 'secret'));
      expect((prepared, staged), (0, 0));
      expect(c.confirmed, isFalse);
      await c.setUp();
      expect((prepared, staged), (1, 1));
      expect(c.confirmed, isTrue);
    },
  );

  for (final staged in [false, true]) {
    test(
      'fresh sign-in grant reaches only the exact logout successor, staged=$staged',
      () async {
        final api = FakeApi(),
            native = FakeNative(),
            custody = FakeSeedCustody();
        var prepare = 0, stage = 0;
        final passkeys = FakePasskey();
        await custody.clearOwner('owner', epoch: 0);
        final c = NativeOfflineEnrollment(
          enrollment: SeedEnrollmentCoordinator(
            native: native,
            api: api,
            passkey: passkeys,
            isCurrent: (_) async => true,
          ),
          custody: custody,
          sync: SeedSyncChannel(channel),
          isCurrent: (_) async => true,
          installId: () async => 'I' * 43,
          prepareExplicitLogoutSuccessor: (_, _) async =>
              fail('no manual path'),
          prepareGrantedLogoutSuccessor: (owner, epoch) async {
            expect((owner, epoch), ('owner', 1));
            expect(api.calls, isEmpty);
            prepare++;
            return () async {
              expect(native.calls, contains('confirm'));
              stage++;
              return staged;
            };
          },
        )..bindOwner('owner');
        addTearDown(c.dispose);
        await c.setUp(grant: const SeedEnrollGrant('grant', 'secret'));
        expect((prepare, stage), (1, 1));
        expect(api.calls, [
          'context',
          'context',
          'enrollBeginWithGrant',
          'finish',
        ]);
        expect(passkeys.count, 0);
        expect(c.confirmed, staged);
        final owner = await custody.readOwnerState('owner');
        expect(owner.epoch, 1);
      },
    );
  }

  test(
    'native positive-loss receipt hides offline copies without re-erasing',
    () async {
      const channel2 = MethodChannel('otpanda.seedSync.keyLossTest');
      final calls = <String>[];
      final retired = <int>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel2, (call) async {
            calls.add(call.method);
            expect(call.method, 'syncNativeLossReceipt');
            return {'through': 0, 'denied': true, 'complete': true};
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel2, null);
      });
      final api = FakeApi(), custody = FakeSeedCustody();
      var online = true;
      final c = NativeOfflineEnrollment(
        enrollment: SeedEnrollmentCoordinator(
          native: FakeNative(),
          api: api,
          passkey: FakePasskey(),
          isCurrent: (_) async => online,
        ),
        custody: custody,
        sync: SeedSyncChannel(channel2),
        isCurrent: (_) async => online,
        installId: () async => 'I' * 43,
        onRetired: (_, through) => retired.add(through),
      )..bindOwner('owner');
      addTearDown(c.dispose);
      await c.setUp();
      expect(c.confirmed, isTrue);
      online = false;
      await custody.clearOwner(
        'owner',
        epoch: 0,
      ); // Native already proved loss and erased.
      await c.eraseUnreadable('owner');
      expect(calls, ['syncNativeLossReceipt']);
      expect(retired, [0]);
      expect(c.enabled, isFalse);
      expect(c.confirmed, isFalse);
      expect(c.message, isNull);
      await custody.enableOwner('owner', epoch: 1);
      await c.eraseUnreadable(
        'owner',
      ); // Stale receipt cannot touch new custody.
      expect(retired, [0]);
      expect((await custody.readOwnerState('owner')).enabled, isTrue);
    },
  );

  test('a sign-in grant never reverses an opt-out', () async {
    final custody = FakeSeedCustody();
    await custody.clearOwner('owner', epoch: 0);
    final api = FakeApi();
    final c = NativeOfflineEnrollment(
      enrollment: SeedEnrollmentCoordinator(
        native: FakeNative(),
        api: api,
        passkey: FakePasskey(),
        isCurrent: (_) async => true,
      ),
      custody: custody,
      sync: SeedSyncChannel(const MethodChannel('unused')),
      isCurrent: (_) async => true,
      installId: () async => 'I' * 43,
    )..bindOwner('owner');
    addTearDown(c.dispose);
    await c.setUp(grant: const SeedEnrollGrant('grant', 'secret'));
    final state = await custody.readOwnerState('owner');
    expect(state.enabled, isFalse, reason: 'the opt-out stands');
    expect(api.calls, isEmpty, reason: 'no enrollment was attempted');
    expect(c.confirmed, isFalse);
  });

  test('a cold sign-in grant cannot finish a canceled manual ON', () async {
    final custody = FakeSeedCustody();
    await custody.clearOwner('owner', epoch: 0);
    await custody.enableOwner('owner', epoch: 1);
    var queried = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'syncPermitsAutomaticEnrollment');
          expect(call.arguments, {'owner': 'owner'});
          queried = true;
          return false;
        });
    final api = FakeApi(), native = FakeNative();
    final c = NativeOfflineEnrollment(
      enrollment: SeedEnrollmentCoordinator(
        native: native,
        api: api,
        passkey: FakePasskey(),
        isCurrent: (_) async => true,
      ),
      custody: custody,
      sync: SeedSyncChannel(channel),
      isCurrent: (_) async => true,
      installId: () async => 'I' * 43,
    )..bindOwner('owner');
    addTearDown(c.dispose);
    await c.setUp(grant: const SeedEnrollGrant('grant', 'secret'));
    expect(queried, isTrue);
    expect(api.calls, isEmpty);
    expect(native.calls, isEmpty);
    expect(c.confirmed, isFalse);
    await c.setUp();
    expect(api.calls, contains('stepUpBegin'));
    expect(c.confirmed, isTrue);
  });

  test(
    'lost bound Discard reply holds the queue until exact settlement',
    () async {
      final custody = FakeSeedCustody();
      final changes = <int?>[];
      final retired = <int>[];
      var discardCalled = false, reconnectRequested = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            expect(call.method, 'syncDisableBound');
            await custody.clearOwner('owner', epoch: 0);
            throw PlatformException(code: 'LOST_RESPONSE');
          });
      final c = NativeOfflineEnrollment(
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
        onEraseCheck: (_, through) => changes.add(through),
        onRetired: (_, through) => retired.add(through),
        onLocalDisabled: (_) => reconnectRequested = true,
      )..bindOwner('owner');
      addTearDown(c.dispose);
      await c.disable(
        proof: (
          owner: 'owner',
          install: 'I' * 43,
          epoch: 0,
          keyId: journalKey,
          current: () => true,
          validate: () async => true,
        ),
        discard: () async => discardCalled = true,
      );
      expect(c.enabled, isFalse);
      expect(c.eraseUnknown, isTrue);
      expect(changes, [0]);
      expect(retired, [0]);
      expect(discardCalled, isFalse);
      expect(reconnectRequested, isTrue);
      c.retiredDiscardSettled('owner', 1);
      c.retiredDiscardSettled('other', 0);
      expect(changes, [0]);
      c.retiredDiscardSettled('owner', 0);
      expect(changes, [0, null]);
      expect(c.eraseUnknown, isFalse);
    },
  );

  test('owner change during install lookup cannot launch enrollment', () async {
    final pending = Completer<String>();
    final native = FakeNative(), api = FakeApi();
    final c = NativeOfflineEnrollment(
      enrollment: SeedEnrollmentCoordinator(
        native: native,
        api: api,
        passkey: FakePasskey(),
        isCurrent: (_) async => true,
      ),
      custody: FakeSeedCustody(),
      sync: SeedSyncChannel(const MethodChannel('unused')),
      isCurrent: (_) async => true,
      installId: () => pending.future,
    );
    c.bindOwner('owner');
    final run = c.setUp();
    await Future<void>.delayed(Duration.zero);
    c.bindOwner('other');
    pending.complete('I' * 43);
    await run;
    expect(api.calls, isEmpty);
    expect(c.confirmed, false);
    expect(c.message, isNull);
    c.dispose();
  });
}
