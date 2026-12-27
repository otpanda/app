import 'package:otpanda_client/import_recovery_journal.dart';
import 'package:otpanda_client/transfer/batch_import_saver.dart';
import 'package:otpanda_client/transfer/import_review.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';

import '../transfer/batch_import_saver_test.dart' show Journal;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_admission_handoff.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_session.dart';

class _Ks implements NativeKeystore {
  @override
  Future<Uint8List> ensureKey() async =>
      Uint8List.fromList([4, ...List.filled(64, 1)]);
  @override
  Future<Uint8List> beginNewKey() => ensureKey();
  @override
  Future<void> commitNewKey() async {}
  @override
  Future<void> discardNewKey() async {}
  @override
  Future<bool> hasPendingKey() async => false;
  @override
  Future<Uint8List> signDer(Uint8List m, {bool pending = false}) async =>
      Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
  @override
  Future<void> deleteKey() async => deleted = true;
  bool deleted = false;
}

class _St implements NativeSecureStore {
  String? id;
  @override
  Future<String?> readDeviceId() async => id;
  @override
  Future<void> writeDeviceId(String v) async => id = v;
  @override
  Future<void> clear() async => id = null;
}

class _Br implements BrowserHandoff {
  @override
  Future<Uri?> run(Uri u) async => null;
}

class _G implements GoogleIdTokenSource {
  @override
  bool get available => true;
  @override
  Future<String?> idToken({required String nonce}) async => 't';
}

class _RenewJournal extends Journal {
  _RenewJournal(this.renew);
  final Future<void> Function() renew;
  @override
  Future<bool> replace(ImportAttempt a, ImportAttempt b) async {
    await renew();
    return super.replace(a, b);
  }
}

void main() {
  late _Ks ks;
  late _St st;
  late Map<String, ({int status, Map<String, dynamic>? body})> routes;
  late List<String> paths;
  Future<void>? renewalGate;
  Completer<void>? renewalEntered;
  int elapsed = 0;
  var now = DateTime.fromMillisecondsSinceEpoch(1000000);

  NativeSessionController make({
    void Function() Function(Duration, void Function())? scheduleRetry,
  }) => NativeSessionController(
    NativeAuth(
      post: (p, b) async {
        paths.add(p);
        if (p == '/auth/native/renew') {
          renewalEntered?.complete();
          await renewalGate;
        }
        return routes[p] ?? (status: 404, body: null);
      },
      keystore: ks,
      browser: _Br(),
      google: _G(),
      store: st,
      apiOrigin: 'https://api.example',
      now: () => now.millisecondsSinceEpoch,
      elapsedMilliseconds: () => elapsed,
      launchUrl: (c, s) => Uri.parse('https://x/#$c$s'),
    ),
    clock: () => now,
    scheduleRetry: scheduleRetry,
  );

  setUp(() {
    ks = _Ks();
    st = _St();
    paths = [];
    renewalGate = null;
    renewalEntered = null;
    elapsed = 0;
    now = DateTime.fromMillisecondsSinceEpoch(1000000);
    routes = {
      '/auth/native/challenge': (
        status: 200,
        body: {'device_id': 'DEV', 'nonce': 'n', 'expires_at': 5},
      ),
    };
  });

  test('a held native settle cannot acquire a Dart-only same-id successor underneath it', () async {
    st.id = 'DEV';
    routes['/auth/native/renew'] = (
      status: 200,
      body: {
        'access': 'original',
        'access_expires_at': now.millisecondsSinceEpoch + 300000,
      },
    );
    final c = make();
    await c.start();
    final original = c.session!;
    final generation = c.signOutSessionGeneration;
    final worker = Completer<bool>();
    final entered = Completer<void>();
    final settling = () async {
      final lease = c.beginExactSignOutFinalization(generation, original)!;
      try {
        entered.complete();
        return await worker.future &&
            c.acceptProtectedLogout(
              original.deviceId,
              cleanupPending: false,
              expectedSessionGeneration: generation,
              finalization: lease,
            );
      } finally {
        c.endExactSignOutFinalization(lease);
      }
    }();
    await entered.future;
    paths.clear();
    routes['/auth/native/renew'] = (
      status: 200,
      body: {
        'access': 'same-device successor',
        'access_expires_at': now.millisecondsSinceEpoch + 300000,
      },
    );
    await c.forceRenew();
    expect(await c.accessToken(), isNull);
    expect(c.signOutSessionGeneration, generation);
    expect(identical(c.session, original), isTrue);
    expect(
      paths,
      isEmpty,
      reason: 'a replacement cannot start on the held old registration',
    );
    expect(
      c.acceptProtectedLogout(
        original.deviceId,
        cleanupPending: false,
        expectedSessionGeneration: generation,
      ),
      isFalse,
    );
    worker.complete(false);
    expect(await settling, isFalse);
    await c.forceRenew();
    expect(c.session?.deviceId, original.deviceId);
    expect(c.session?.access, 'same-device successor');
    expect(c.signOutSessionGeneration, isNot(generation));
    expect(
      c.acceptProtectedLogout(
        original.deviceId,
        cleanupPending: false,
        expectedSessionGeneration: generation,
      ),
      isFalse,
    );
    expect(c.session?.access, 'same-device successor');
    expect(ks.deleted, isFalse);
  });

  test('a pending same-device Dart transition outranks acquiring native settlement authority', () async {
    st.id = 'DEV';
    routes['/auth/native/renew'] = (
      status: 200,
      body: {
        'access': 'original',
        'access_expires_at': now.millisecondsSinceEpoch + 300000,
      },
    );
    final c = make();
    await c.start();
    final original = c.session!;
    final generation = c.signOutSessionGeneration;
    final release = Completer<void>();
    renewalEntered = Completer<void>();
    renewalGate = release.future;
    routes['/auth/native/renew'] = (
      status: 200,
      body: {
        'access': 'same-device successor',
        'access_expires_at': now.millisecondsSinceEpoch + 300000,
      },
    );
    final refreshing = c.forceRenew();
    await renewalEntered!.future;
    expect(c.beginExactSignOutFinalization(generation, original), isNull);
    release.complete();
    await refreshing;
    expect(c.session?.deviceId, original.deviceId);
    expect(c.session?.access, 'same-device successor');
    expect(c.beginExactSignOutFinalization(generation, original), isNull);
  });

  test('a replaced controller cannot start while the disposed owner still holds the exact native settle reservation', () async {
    st.id = 'DEV';
    routes['/auth/native/renew'] = (
      status: 200,
      body: {
        'access': 'before engine loss',
        'access_expires_at': now.millisecondsSinceEpoch + 300000,
      },
    );
    final first = make();
    await first.start();
    final oldNative = Completer<void>();
    final reservation = first.beginExactSignOutFinalization(
      first.signOutSessionGeneration,
      first.session!,
    )!;
    final oldCompletion = oldNative.future.then(
      (_) => first.endExactSignOutFinalization(reservation),
    );
    first.dispose();
    routes['/auth/native/renew'] = (
      status: 200,
      body: {
        'access': 'new engine generation',
        'access_expires_at': now.millisecondsSinceEpoch + 300000,
      },
    );
    final second = make();
    addTearDown(second.dispose);
    expect(oldNative.isCompleted, isFalse);
    try {
      await second.start();
      expect(second.session, isNull);
      expect(second.phase, NativeSessionPhase.unknown);
      expect(first.exactSignOutFinalizing, isTrue);
    } finally {
      oldNative.complete();
    }
    await oldCompletion;
    await second.start();
    expect(second.session?.deviceId, 'DEV');
    expect(second.session?.access, 'new engine generation');
  });

  test('start: nothing stored is signedOut without any network call', () async {
    final c = make();
    await c.start();
    expect(c.phase, NativeSessionPhase.signedOut);
    expect(paths, isEmpty);
  });

  test(
    'start renews from the stored device; accessToken reuses while fresh',
    () async {
      st.id = 'DEV';
      routes['/auth/native/renew'] = (
        status: 200,
        body: {
          'access': 'A1',
          'access_expires_at': now.millisecondsSinceEpoch + 300000,
        },
      );
      final c = make();
      await c.start();
      expect(c.phase, NativeSessionPhase.signedIn);
      final epoch = c.identityEpoch;
      final old = c.session;
      paths.clear();
      expect(await c.accessToken(), 'A1');
      expect(paths, isEmpty);
      now = now.add(const Duration(seconds: 250)); // < 60 s left
      routes['/auth/native/renew'] = (
        status: 200,
        body: {
          'access': 'A2',
          'access_expires_at': now.millisecondsSinceEpoch + 300000,
        },
      );
      expect(await c.accessToken(), 'A2');
      expect(c.identityEpoch, epoch);
      expect(identical(c.session, old), false);
    },
  );

  test('15 minute access stays fresh at 5 minutes and renews at the 60 second margin', () async {
    st.id = 'DEV';
    final issued = now;
    routes['/auth/native/renew'] = (
      status: 200,
      body: {
        'access': 'A15',
        'access_expires_at': issued.millisecondsSinceEpoch + 900000,
      },
    );
    final c = make();
    await c.start();
    expect(c.phase, NativeSessionPhase.signedIn);
    paths.clear();
    now = issued.add(const Duration(minutes: 5));
    expect(await c.accessToken(), 'A15');
    expect(paths, isEmpty);
    now = issued.add(const Duration(seconds: 839));
    expect(await c.accessToken(), 'A15');
    expect(paths, isEmpty);
    now = issued.add(const Duration(seconds: 840));
    routes['/auth/native/renew'] = (
      status: 200,
      body: {
        'access': 'A15renew',
        'access_expires_at': now.millisecondsSinceEpoch + 900000,
      },
    );
    expect(await c.accessToken(), 'A15renew');
    expect(paths, ['/auth/native/challenge', '/auth/native/renew']);
  });

  test(
    'two 401s: sign-in required, key and id kept; outage: offline, kept',
    () async {
      st.id = 'DEV';
      routes['/auth/native/renew'] = (
        status: 401,
        body: {'error': 'invalid_grant'},
      );
      final c = make();
      await c.start();
      expect(c.phase, NativeSessionPhase.signInRequired);
      expect(st.id, 'DEV');
      expect(ks.deleted, isFalse);
      routes['/auth/native/renew'] = (status: 503, body: null);
      await c.start();
      expect(c.phase, NativeSessionPhase.offline);
      expect(st.id, 'DEV');
    },
  );

  test(
    'google browser_required falls back to browser (cancelled here)',
    () async {
      routes['/auth/native/google/begin'] = (
        status: 200,
        body: {'nonce': 'N', 'expires_at': 9},
      );
      routes['/auth/native/google/complete'] = (
        status: 409,
        body: {'error': 'browser_required'},
      );
      final c = make();
      await c.start();
      await c.signInWithGoogle();
      expect(c.phase, NativeSessionPhase.signedOut);
      expect(c.lastError, 'cancelled'); // browser path reached, user cancelled
    },
  );

  Future<NativeSessionController> signInWithBothGrants() async {
    routes['/auth/native/google/begin'] = (
      status: 200,
      body: {'nonce': 'N', 'expires_at': 9},
    );
    routes['/auth/native/google/complete'] = (
      status: 200,
      body: {
        'device_id': 'DEV',
        'access': 'A1',
        'access_expires_at': now.millisecondsSinceEpoch + 300000,
        'enroll_grant': 'otpda_${'e' * 55}',
        'seed_enroll_grant': 'otpda_${'s' * 55}',
      },
    );
    final c = make();
    addTearDown(c.dispose);
    await c.signInWithGoogle();
    expect(c.session?.enrollGrant, isNotNull);
    expect(c.session?.seedGrant, isNotNull);
    expect(c.session?.seedSecret, isNotNull);
    return c;
  }

  void renewed({String? device}) {
    routes['/auth/native/renew'] = (
      status: 200,
      body: {
        'device_id': ?device,
        'access': 'A2',
        'access_expires_at': now.millisecondsSinceEpoch + 300000,
      },
    );
  }

  test(
    'consuming first enrollment leaves the separate seed grant intact',
    () async {
      final c = await signInWithBothGrants();
      final initial = c.session!;
      c.consumeEnrollGrant();
      expect(c.session!.enrollGrant, isNull);
      expect(c.session!.grantAtMs, isNull);
      expect(c.session!.seedGrant, initial.seedGrant);
      expect(c.session!.seedSecret, initial.seedSecret);
      expect(c.session!.hasFreshSeedGrant, isTrue);
    },
  );

  test(
    'same-device renewal carries the seed grant but not first enrollment',
    () async {
      final c = await signInWithBothGrants();
      final initial = c.session!;
      elapsed = 99000;
      renewed();
      await c.forceRenew();
      expect(c.session!.access, 'A2');
      expect(c.session!.enrollGrant, isNull);
      expect(c.session!.seedGrant, initial.seedGrant);
      expect(c.session!.seedSecret, initial.seedSecret);
      expect(c.session!.hasFreshSeedGrant, isTrue);
    },
  );

  for (final (label, age, device) in [
    ('expired', 100, null),
    ('negative elapsed age', -1, null),
  ]) {
    test('renewal drops the seed grant for $label', () async {
      final c = await signInWithBothGrants();
      elapsed = age * 1000;
      renewed(device: device);
      await c.forceRenew();
      expect(c.session!.access, 'A2');
      expect(c.session!.seedGrant, isNull);
      expect(c.session!.seedSecret, isNull);
      expect(c.session!.hasFreshSeedGrant, isFalse);
    });
  }

  test(
    'mismatched native renewal cannot replace the current registration',
    () async {
      final c = await signInWithBothGrants();
      final original = c.session;
      final epoch = c.identityEpoch;
      renewed(device: 'OTHER');
      await c.forceRenew();
      expect(c.phase, NativeSessionPhase.offline);
      expect(c.lastError, 'protocol');
      expect(c.session, same(original));
      expect(c.identityEpoch, epoch);
      expect(st.id, 'DEV');
      expect(ks.deleted, isFalse);
    },
  );

  test('renewal cannot revive a grant consumed during the request', () async {
    final c = await signInWithBothGrants();
    final gate = Completer<void>();
    renewalGate = gate.future;
    final entered = renewalEntered = Completer<void>();
    renewed();
    final pending = c.forceRenew();
    await entered.future;
    c.consumeSeedGrant();
    gate.complete();
    await pending;
    expect(c.session!.access, 'A2');
    expect(c.session!.seedGrant, isNull);
  });

  for (final rollback in [false, true]) {
    test('first enrollment drops an elapsed-stale seed, rollback=$rollback', () async {
      final c = await signInWithBothGrants();
      elapsed = 100000;
      if (rollback) now = now.subtract(const Duration(hours: 1));
      c.consumeEnrollGrant();
      expect(c.session!.seedGrant, isNull);
      expect(c.session!.seedSecret, isNull);
      expect(c.session!.hasFreshSeedGrant, isFalse);
    });
  }

  test('wall rollback cannot extend the original grant even after both copies', () async {
    final c = await signInWithBothGrants();
    elapsed = 99000;
    now = now.subtract(const Duration(hours: 1));
    c.consumeEnrollGrant();
    renewed();
    await c.forceRenew();
    expect(c.session!.hasFreshSeedGrant, isTrue);
    elapsed = 100000;
    expect(c.session!.hasFreshSeedGrant, isFalse);
  });

  test(
    'stale renewal cannot replace a new sign-in to the same device',
    () async {
      final c = await signInWithBothGrants();
      final epoch = c.identityEpoch;
      final gate = Completer<void>();
      renewalGate = gate.future;
      final entered = renewalEntered = Completer<void>();
      renewed();
      final pending = c.forceRenew();
      await entered.future;
      routes['/auth/native/logout'] = (status: 204, body: null);
      await c.signOut();
      expect(c.phase, NativeSessionPhase.signedOut);
      await c.signInWithGoogle();
      expect(c.identityEpoch, isNot(epoch));
      expect(c.session!.deviceId, 'DEV');
      expect(c.session!.hasFreshSeedGrant, isTrue);
      final newSession = c.session;
      gate.complete();
      await pending;
      expect(c.session, same(newSession));
      expect(c.session!.access, 'A1');
      expect(c.session!.hasFreshSeedGrant, isTrue);
    },
  );

  for (final result in [200, 503]) {
    test(
      'old renewal result $result cannot revive or pause confirmed sign-out',
      () async {
        final c = await signInWithBothGrants();
        final gate = Completer<void>();
        renewalGate = gate.future;
        final entered = renewalEntered = Completer<void>();
        renewed();
        if (result != 200) {
          routes['/auth/native/renew'] = (status: result, body: null);
        }
        final pending = c.forceRenew();
        await entered.future;
        routes['/auth/native/logout'] = (status: 204, body: null);
        await c.signOut();
        gate.complete();
        await pending;
        expect(c.phase, NativeSessionPhase.signedOut);
        expect(c.session, isNull);
        expect(c.lastError, isNull);
      },
    );
  }

  test(
    'new registration renewal does not coalesce with the retired request',
    () async {
      final c = await signInWithBothGrants();
      final gate = Completer<void>();
      renewalGate = gate.future;
      final entered = renewalEntered = Completer<void>();
      renewed();
      final pending = c.forceRenew();
      await entered.future;
      routes['/auth/native/logout'] = (status: 204, body: null);
      await c.signOut();
      await c.signInWithGoogle();
      renewalGate = null;
      renewalEntered = null;
      await c.forceRenew().timeout(const Duration(seconds: 2));
      expect(c.session!.access, 'A2');
      final newSession = c.session;
      gate.complete();
      await pending;
      expect(c.session, same(newSession));
    },
  );

  for (final reply in [false, true]) {
    for (final nextDevice in <String?>[null, 'DEV', 'NEW']) {
      test(
        'delayed native admission reply $reply after retirement to $nextDevice does not continue',
        () async {
          final c = await signInWithBothGrants();
          final fence = NativeAdmissionSessionFence(c);
          final entered = Completer<void>(), stage = Completer<bool>();
          var continuations = 0;
          final pending = runNativeAdmissionHandoff(
            current: () => fence.current,
            resume: () {
              entered.complete();
              return stage.future;
            },
            continueAdmission: (resumed) async {
              continuations++;
              c.consumeSeedGrant();
            },
          );
          await entered.future;
          routes['/auth/native/logout'] = (status: 204, body: null);
          await c.signOut();
          expect(c.phase, NativeSessionPhase.signedOut);
          if (nextDevice != null) {
            final old = routes['/auth/native/google/complete']!.body!;
            routes['/auth/native/google/complete'] = (
              status: 200,
              body: {...old, 'device_id': nextDevice},
            );
            await c.signInWithGoogle();
            expect(c.session?.deviceId, nextDevice);
            expect(c.session?.hasFreshSeedGrant, true);
          }
          final currentSession = c.session;
          stage.complete(reply);
          await pending;
          expect(continuations, 0);
          expect(c.session, same(currentSession));
        },
      );
    }

    test(
      'current admission handles native reply $reply after token renewal',
      () async {
        final c = await signInWithBothGrants();
        final fence = NativeAdmissionSessionFence(c);
        final stage = Completer<bool>();
        final outcomes = <bool>[];
        final pending = runNativeAdmissionHandoff(
          current: () => fence.current,
          resume: () => stage.future,
          continueAdmission: (resumed) async => outcomes.add(resumed),
        );
        renewed();
        await c.forceRenew();
        expect(c.session?.access, 'A2');
        stage.complete(reply);
        await pending;
        expect(outcomes, [reply]);
      },
    );
  }

  for (final oldReply in [false, true]) {
    test(
      'resume during delayed stage ($oldReply) queues one fresh admission for the same login',
      () async {
        final c = await signInWithBothGrants();
        final queue = NativeAdmissionQueue();
        final entered = Completer<void>(), staleStage = Completer<bool>();
        final freshEntered = Completer<void>(), freshStage = Completer<bool>();
        final completed = <int>[];
        var starts = 0, foregroundEpoch = 0;
        var foreground = true;
        Future<void> admit({bool lifecycle = false}) async {
          if (!foreground || !queue.tryBegin(retryIfBusy: lifecycle)) return;
          final attempt = ++starts;
          final epoch = foregroundEpoch;
          final fence = NativeAdmissionSessionFence(c);
          bool current() =>
              foreground && foregroundEpoch == epoch && fence.current;
          try {
            await runNativeAdmissionHandoff(
              current: current,
              resume: () {
                if (attempt == 1) {
                  entered.complete();
                  return staleStage.future;
                }
                if (attempt != 2) fail('unexpected repeat admission');
                freshEntered.complete();
                return freshStage.future;
              },
              continueAdmission: (_) async => completed.add(attempt),
            );
          } finally {
            if (queue.finish(leaseInvalidated: !current())) await admit();
          }
        }

        final original = c.session;
        final pending = admit();
        await entered.future;
        foreground = false;
        foregroundEpoch++;
        foreground = true;
        await admit(lifecycle: true); // resume while the first stage is pending
        await admit(lifecycle: true); // an unlock during the same busy period
        expect(starts, 1);
        staleStage.complete(oldReply);
        await freshEntered.future;
        expect(completed, isEmpty);
        await admit(); // an ordinary notification must not enqueue a third run
        freshStage.complete(true);
        await pending;
        expect(c.session, same(original));
        expect(starts, 2);
        expect(completed, [2]);
        expect(queue.busy, false);
      },
    );
  }

  test('a busy resume notification does not retry an unretired lease', () {
    final queue = NativeAdmissionQueue();
    expect(queue.tryBegin(), true);
    expect(queue.tryBegin(retryIfBusy: true), false);
    expect(queue.finish(leaseInvalidated: false), false);
    expect(queue.tryBegin(), true);
    expect(queue.finish(leaseInvalidated: true), false);
  });

  test('signOut: failure keeps signedIn state; 204 signs out', () async {
    st.id = 'DEV';
    routes['/auth/native/renew'] = (
      status: 200,
      body: {
        'access': 'A',
        'access_expires_at': now.millisecondsSinceEpoch + 300000,
      },
    );
    final c = make();
    await c.start();
    routes['/auth/native/logout'] = (status: 401, body: null);
    await c.signOut();
    expect(c.phase, NativeSessionPhase.signedIn);
    expect(c.lastError, 'invalid_grant');
    routes['/auth/native/logout'] = (status: 204, body: null);
    await c.signOut();
    expect(c.phase, NativeSessionPhase.signedOut);
    expect(st.id, isNull);
  });
  test('renewal during prompt and terminal persistence keeps same flow usable for second import', () async {
    st.id = 'DEV';
    routes['/auth/native/renew'] = (
      status: 200,
      body: {
        'access': 'renewed',
        'access_expires_at': now.millisecondsSinceEpoch + 300000,
      },
    );
    final c = make();
    await c.start();
    final epoch = c.identityEpoch;
    Future<bool> current() async =>
        c.identityEpoch == epoch &&
        c.phase == NativeSessionPhase.signedIn &&
        c.session?.deviceId == 'DEV';
    final journal = _RenewJournal(c.forceRenew);
    var begins = 0;
    final nonces = <Object?>[];
    final saver = BatchImportSaver(
      current: current,
      nowMs: () => 1000000,
      recovery: ImportRecoveryBarrier(
        journal: journal,
        ownerId: 'owner',
        deviceId: 'DEV',
        current: current,
        fence: (b) async => (status: 503, body: null),
      ),
      post: (path, body) async {
        if (path.endsWith('batch-begin')) {
          begins++;
          nonces.add(body['batchNonce']);
          // A silent token renewal can land mid-request; the same session
          // epoch keeps the flow usable.
          await c.forceRenew();
          return (
            status: 201,
            body: <String, dynamic>{
              'protocol': 3,
              'status': 'saved',
              'entryIds': ['entry$begins'],
            },
          );
        }
        return (status: 503, body: null);
      },
    );
    final accounts = [
      OtpAccount(
        issuer: 'Synthetic',
        accountName: 'a',
        secret: Uint8List.fromList(List.filled(20, 42)),
      ),
    ];
    expect(await saver.save(accounts), ImportSaveOutcome.saved);
    expect(journal.value?.outcome, 'saved');
    expect(c.identityEpoch, epoch);
    expect(await saver.save(accounts), ImportSaveOutcome.blocked);
    expect(begins, 1);
    expect(await saver.acknowledgeShown(), true);
    expect(await saver.save(accounts), ImportSaveOutcome.saved);
    expect(begins, 2);
    expect(nonces.toSet().length, 2);
    expect(c.identityEpoch, epoch);
    expect(journal.value?.outcome, 'saved');
  });

  test(
    'offline renewal retries on a backoff and recovers when the network '
    'returns',
    () async {
      st.id = 'DEV';
      routes['/auth/native/renew'] = (status: 503, body: null);
      final retries = <_Retry>[];
      final c = make(
        scheduleRetry: (delay, action) {
          final r = _Retry(delay, action);
          retries.add(r);
          return () => r.cancelled = true;
        },
      );
      await c.start();
      expect(c.phase, NativeSessionPhase.offline);
      expect(retries.map((r) => r.delay), [const Duration(seconds: 5)]);

      // Still down: the retry renews, stays offline, next backoff is 15 s.
      retries.last.fire();
      await pumpEventQueue();
      expect(c.phase, NativeSessionPhase.offline);
      expect(
        retries.map((r) => r.delay),
        [const Duration(seconds: 5), const Duration(seconds: 15)],
      );

      // Back online: the pending retry renews straight into signedIn.
      routes['/auth/native/renew'] = (
        status: 200,
        body: {
          'access': 'A2',
          'access_expires_at': now.millisecondsSinceEpoch + 300000,
        },
      );
      retries.last.fire();
      await pumpEventQueue();
      expect(c.phase, NativeSessionPhase.signedIn);
      expect(c.session?.access, 'A2');
      expect(retries, hasLength(2)); // no further retry once recovered
      expect(retries.where((r) => r.pending), isEmpty);
      c.dispose();
    },
  );

  test(
    'offline retry backoff caps and signOut cancels the pending retry',
    () async {
      st.id = 'DEV';
      routes['/auth/native/renew'] = (status: 503, body: null);
      routes['/auth/native/logout'] = (status: 204, body: null);
      final retries = <_Retry>[];
      final c = make(
        scheduleRetry: (delay, action) {
          final r = _Retry(delay, action);
          retries.add(r);
          return () => r.cancelled = true;
        },
      );
      await c.start();
      for (var i = 0; i < 4; i++) {
        retries.last.fire();
        await pumpEventQueue();
      }
      expect(
        retries.map((r) => r.delay),
        [
          const Duration(seconds: 5),
          const Duration(seconds: 15),
          const Duration(seconds: 45),
          const Duration(minutes: 2),
          const Duration(minutes: 2), // capped
        ],
      );
      await c.signOut();
      expect(c.phase, NativeSessionPhase.signedOut);
      expect(retries.last.cancelled, isTrue);
      // A stale fire after sign-out must not renew.
      final calls = paths.where((p) => p == '/auth/native/renew').length;
      retries.last.fire();
      await pumpEventQueue();
      expect(paths.where((p) => p == '/auth/native/renew').length, calls);
      c.dispose();
    },
  );
}

class _Retry {
  _Retry(this.delay, this.action);
  final Duration delay;
  final void Function() action;
  bool cancelled = false;
  bool fired = false;
  bool get pending => !cancelled && !fired;
  void fire() {
    if (cancelled || fired) return;
    fired = true;
    action();
  }
}
