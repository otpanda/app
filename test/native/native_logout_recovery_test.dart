import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_logout_recovery.dart';

const old = (
  owner: 'owner',
  install: 'installation',
  device: 'first',
  epoch: 4,
  incarnation: 'old-workspace',
  renewalFingerprint:
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  seedKeyId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
);
const newer = (
  owner: 'owner',
  install: 'installation',
  device: 'first',
  epoch: 4,
  incarnation: 'new-workspace',
  renewalFingerprint:
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  seedKeyId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
);
const prepared = LogoutJournalEntry.prepared(old, 'opaque fake request');

final class _Journal implements NativeLogoutJournal {
  LogoutJournalEntry? durable;
  bool unavailable = false;
  bool withholdPublication = false;
  bool withholdClear = false;
  Future<void> Function()? afterPrepared;
  Future<void> Function()? beforeConfirmed;

  @override
  Future<LogoutJournalEntry?> read() async {
    if (unavailable) throw StateError('unreadable test store');
    return durable;
  }

  @override
  Future<bool> prepareIfAbsent(LogoutJournalEntry prepared) async {
    if (durable != null) return false;
    durable = prepared;
    await afterPrepared?.call();
    return true;
  }

  @override
  Future<bool> replaceExact(
    LogoutJournalEntry expected,
    LogoutJournalEntry confirmed,
  ) async {
    await beforeConfirmed?.call();
    if (withholdPublication || durable != expected) return false;
    durable = confirmed;
    return true;
  }

  @override
  Future<bool> clearExact(LogoutJournalEntry confirmed) async {
    if (withholdClear || durable != confirmed) return false;
    durable = null;
    return true;
  }
}

// Test-only durable cell with synthetic contents. No production adapter
// may store a signed request this way. Synchronous CAS is scoped to this
// single worker fixture; it is not a native lock or power-loss test.
final class _FixtureCell implements ProtectedLogoutJournalCell {
  _FixtureCell(this.file);
  final File file;

  String? _read() => file.existsSync() ? file.readAsStringSync() : null;

  @override
  Future<String?> read() async => _read();

  @override
  Future<bool> compareAndSwap(String? expected, String? replacement) async {
    if (expected != _read()) return false;
    if (replacement == null) {
      if (file.existsSync()) file.deleteSync();
    } else {
      File('${file.path}.new')
        ..writeAsStringSync(replacement, flush: true)
        ..renameSync(file.path);
    }
    return true;
  }
}

final class _Cleanup implements NativeConfirmedLogoutCleanup {
  LogoutWorkspace current = old;
  bool finish = true;
  bool credentialsFinished = true;
  final calls = <LogoutWorkspace>[];
  final denied = <LogoutWorkspace>{};
  final erased = <LogoutWorkspace>{};

  @override
  Future<LogoutCleanupStep> finishCredentialsExact(
    LogoutWorkspace expected,
  ) async {
    expect(erased.contains(expected), isTrue);
    return credentialsFinished
        ? LogoutCleanupStep.complete
        : LogoutCleanupStep.pending;
  }

  @override
  Future<LogoutCleanupStep> denyThenEraseExact(LogoutWorkspace expected) async {
    calls.add(expected);
    if (expected != current) return LogoutCleanupStep.superseded;
    if (erased.contains(expected)) return LogoutCleanupStep.complete;
    denied.add(expected);
    if (!finish) return LogoutCleanupStep.pending;
    erased.add(expected);
    return LogoutCleanupStep.complete;
  }
}

// Cold cleanup can verify existing exact native proof, never invent it.
final class _TicketlessColdCleanup implements NativeConfirmedLogoutCleanup {
  _TicketlessColdCleanup({
    this.nativeDeny = false,
    this.nativeTerminal = false,
  });
  final bool nativeDeny;
  final bool nativeTerminal;
  final steps = <String>[];

  @override
  Future<LogoutCleanupStep> denyThenEraseExact(LogoutWorkspace expected) async {
    expect(expected, old);
    steps.add('verify old storage deny');
    return nativeDeny ? LogoutCleanupStep.complete : LogoutCleanupStep.pending;
  }

  @override
  Future<LogoutCleanupStep> finishCredentialsExact(
    LogoutWorkspace expected,
  ) async {
    expect(expected, old);
    steps.add('verify old credential terminal');
    return nativeTerminal
        ? LogoutCleanupStep.complete
        : LogoutCleanupStep.pending;
  }
}

void main() {
  late _Journal journal;
  late _Cleanup cleanup;
  late List<String> sent;
  late int code;
  late bool droppedReply;

  NativeLogoutRecovery fresh() =>
      NativeLogoutRecovery(journal: journal, cleanup: cleanup);

  Future<int> sendLive(LogoutWorkspace scope, String body) async {
    expect(scope, journal.durable?.workspace);
    expect(journal.durable?.signedRequest, body, reason: 'persist before send');
    sent.add(body);
    if (droppedReply) throw StateError('reply lost');
    return code;
  }

  setUp(() {
    journal = _Journal();
    cleanup = _Cleanup();
    sent = [];
    code = 204;
    droppedReply = false;
  });

  test('missing and unreadable journal do not submit or erase', () async {
    expect(await fresh().resume(), NativeLogoutRecoveryResult.noWork);
    journal.unavailable = true;
    expect(await fresh().resume(), NativeLogoutRecoveryResult.unavailable);
    expect(sent, isEmpty);
    expect(cleanup.calls, isEmpty);
  });

  test('an explicit refusal does not authorize cleanup', () async {
    code = 401;
    expect(
      await fresh().begin(prepared, dispatchLive: sendLive),
      NativeLogoutRecoveryResult.unconfirmed,
    );
    expect(journal.durable?.phase, LogoutJournalPhase.prepared);
    expect(cleanup.calls, isEmpty);
  });

  test(
    'after a lost reply restart leaves PREPARED intact and does not send',
    () async {
      droppedReply = true;
      expect(
        await fresh().begin(prepared, dispatchLive: sendLive),
        NativeLogoutRecoveryResult.unconfirmed,
      );
      expect(cleanup.calls, isEmpty);
      droppedReply = false;
      expect(
        await fresh().resume(),
        NativeLogoutRecoveryResult.preparedUnresolved,
      );
      expect(sent, [prepared.signedRequest]);
      expect(cleanup.calls, isEmpty);
      expect(journal.durable?.phase, LogoutJournalPhase.prepared);
    },
  );

  test('an unpersisted 204 is not erase authority', () async {
    journal.withholdPublication = true;
    expect(
      await fresh().begin(prepared, dispatchLive: sendLive),
      NativeLogoutRecoveryResult.cleanupPending,
    );
    expect(journal.durable?.phase, LogoutJournalPhase.prepared);
    expect(cleanup.calls, isEmpty);
    journal.withholdPublication = false;
    expect(
      await fresh().resume(),
      NativeLogoutRecoveryResult.preparedUnresolved,
    );
    expect(sent, [prepared.signedRequest]);
    expect(cleanup.calls, isEmpty);
    expect(journal.durable?.phase, LogoutJournalPhase.prepared);
  });

  test(
    'durably confirmed operation resumes local cleanup without resending',
    () async {
      cleanup.finish = false;
      expect(
        await fresh().begin(prepared, dispatchLive: sendLive),
        NativeLogoutRecoveryResult.cleanupPending,
      );
      expect(journal.durable?.phase, LogoutJournalPhase.confirmed);
      expect(cleanup.denied, {old});
      expect(cleanup.erased, isEmpty);
      cleanup.finish = true;
      expect(await fresh().resume(), NativeLogoutRecoveryResult.complete);
      expect(sent, hasLength(1));
      expect(cleanup.erased, {old});
    },
  );

  test(
    'restart before dispatch leaves the exact PREPARED file untouched',
    () async {
      final dir = Directory.systemTemp.createTempSync(
        'logout-prepared-fixture-',
      );
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/test-record');
      NativeLogoutJournal reopen() =>
          ProtectedNativeLogoutJournal(_FixtureCell(file));
      expect(await reopen().prepareIfAbsent(prepared), isTrue);
      final before = file.readAsBytesSync();
      for (var launches = 0; launches < 2; launches++) {
        final restarted = NativeLogoutRecovery(
          journal: reopen(),
          cleanup: cleanup,
        );
        expect(
          await restarted.resume(),
          NativeLogoutRecoveryResult.preparedUnresolved,
        );
        expect(file.readAsBytesSync(), before);
        expect(cleanup.calls, isEmpty);
      }
      final otherDecision = LogoutJournalEntry.prepared(
        newer,
        'different fixture request',
      );
      final newerAction = NativeLogoutRecovery(
        journal: reopen(),
        cleanup: cleanup,
      );
      expect(
        await newerAction.begin(
          otherDecision,
          dispatchLive: (_, _) async {
            fail('the unresolved journal cannot be adopted or dispatched');
          },
        ),
        NativeLogoutRecoveryResult.unavailable,
      );
      expect(file.readAsBytesSync(), before);
    },
  );

  test(
    'stored confirmation survives reopening a new journal instance',
    () async {
      final dir = Directory.systemTemp.createTempSync(
        'logout-journal-fixture-',
      );
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/test-record');
      NativeLogoutRecovery reopen() => NativeLogoutRecovery(
        journal: ProtectedNativeLogoutJournal(_FixtureCell(file)),
        cleanup: cleanup,
      );
      Future<int> dispatch(LogoutWorkspace scope, String value) async {
        expect(scope, old);
        sent.add(value);
        return 204;
      }

      cleanup.finish = false;
      expect(
        await reopen().begin(prepared, dispatchLive: dispatch),
        NativeLogoutRecoveryResult.cleanupPending,
      );
      expect(file.existsSync(), isTrue);
      cleanup.current = newer;
      expect(await reopen().resume(), NativeLogoutRecoveryResult.superseded);
      expect(cleanup.erased, isEmpty);
      expect(sent, [prepared.signedRequest]);
      cleanup.current = old;
      cleanup.finish = true;
      expect(await reopen().resume(), NativeLogoutRecoveryResult.complete);
      expect(file.existsSync(), isFalse);
    },
  );

  test('unreadable serialized journal is not absence', () async {
    final dir = Directory.systemTemp.createTempSync('logout-journal-fixture-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/test-record')
      ..writeAsStringSync('incomplete synthetic record');
    final coord = NativeLogoutRecovery(
      journal: ProtectedNativeLogoutJournal(_FixtureCell(file)),
      cleanup: cleanup,
    );
    expect(await coord.resume(), NativeLogoutRecoveryResult.unavailable);
    expect(
      await coord.begin(prepared, dispatchLive: sendLive),
      NativeLogoutRecoveryResult.unavailable,
    );
    expect(cleanup.calls, isEmpty);
    expect(file.readAsStringSync(), 'incomplete synthetic record');
  });

  test('an unpersisted positive receipt never calls live retirement', () async {
    journal.withholdPublication = true;
    expect(
      await fresh().begin(
        prepared,
        dispatchLive: sendLive,
        finishLiveCredentials: (_) async {
          fail('an unpersisted receipt is not exact retirement authority');
        },
      ),
      NativeLogoutRecoveryResult.cleanupPending,
    );
    expect(journal.durable?.phase, LogoutJournalPhase.prepared);
    expect(cleanup.calls, isEmpty);
  });

  test(
    'replacement while PREPARED publication is held prevents live dispatch',
    () async {
      final publishing = Completer<void>(), release = Completer<void>();
      journal.afterPrepared = () async {
        publishing.complete();
        await release.future;
      };
      var liveRegistration = Object();
      final intended = liveRegistration;
      final run = fresh().begin(
        prepared,
        dispatchLive: (scope, request) async {
          if (!identical(liveRegistration, intended)) return 0;
          sent.add(request);
          return 204;
        },
      );
      await publishing.future;
      liveRegistration = Object();
      release.complete();
      expect(await run, NativeLogoutRecoveryResult.unconfirmed);
      expect(sent, isEmpty);
      expect(cleanup.calls, isEmpty);
      expect(journal.durable?.phase, LogoutJournalPhase.prepared);
    },
  );

  for (final heldPublication in [false, true]) {
    test(
      'same-id successor never receives old live effects: held publication $heldPublication',
      () async {
        final request = Completer<void>(), reply = Completer<void>();
        final publishing = Completer<void>(), release = Completer<void>();
        if (heldPublication) {
          journal.beforeConfirmed = () async {
            publishing.complete();
            await release.future;
          };
        }
        var liveRegistration = Object();
        final intended = liveRegistration;
        final effects = <LogoutWorkspace>[];
        final run = fresh().begin(
          prepared,
          dispatchLive: (scope, body) async {
            expect(scope, old);
            sent.add(body);
            request.complete();
            await reply.future;
            return 204;
          },
          denyLiveStorage: (scope) async {
            if (!identical(liveRegistration, intended)) {
              return LogoutCleanupStep.superseded;
            }
            effects.add(scope);
            return LogoutCleanupStep.complete;
          },
          finishLiveCredentials: (scope) async {
            effects.add(scope);
            return LogoutCleanupStep.complete;
          },
        );
        await request.future;
        if (heldPublication) {
          reply.complete();
          await publishing.future;
        }
        expect(newer.device, old.device);
        expect(newer.renewalFingerprint, old.renewalFingerprint);
        liveRegistration = Object();
        if (heldPublication) {
          release.complete();
        } else {
          reply.complete();
        }
        expect(await run, NativeLogoutRecoveryResult.superseded);
        expect(sent, [prepared.signedRequest]);
        expect(journal.durable?.phase, LogoutJournalPhase.confirmed);
        expect(journal.durable?.workspace, old);
        expect(effects, isEmpty);
      },
    );
  }

  test(
    'cold confirmed boundaries never dispatch or invent new native proof',
    () async {
      final dir = Directory.systemTemp.createTempSync(
        'logout-confirmed-boundaries-',
      );
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/test-record');
      NativeLogoutJournal reopen() =>
          ProtectedNativeLogoutJournal(_FixtureCell(file));
      final starter = NativeLogoutRecovery(journal: reopen(), cleanup: cleanup);
      expect(
        await starter.begin(
          prepared,
          dispatchLive: (scope, body) async {
            expect(scope, old);
            sent.add(body);
            return 204;
          },
          denyLiveStorage: (_) async => LogoutCleanupStep.pending,
        ),
        NativeLogoutRecoveryResult.cleanupPending,
      );
      final confirmed = file.readAsBytesSync();
      expect((await reopen().read())?.phase, LogoutJournalPhase.confirmed);

      Future<NativeLogoutRecoveryResult> relaunch(
        _TicketlessColdCleanup native,
      ) => NativeLogoutRecovery(journal: reopen(), cleanup: native).resume();

      final beforeDeny = _TicketlessColdCleanup();
      expect(
        await relaunch(beforeDeny),
        NativeLogoutRecoveryResult.cleanupPending,
      );
      expect(beforeDeny.steps, ['verify old storage deny']);
      expect(file.readAsBytesSync(), confirmed);
      final afterDeny = _TicketlessColdCleanup(nativeDeny: true);
      expect(
        await relaunch(afterDeny),
        NativeLogoutRecoveryResult.cleanupPending,
      );
      expect(afterDeny.steps, [
        'verify old storage deny',
        'verify old credential terminal',
      ]);
      expect(file.readAsBytesSync(), confirmed);
      final afterTerminal = _TicketlessColdCleanup(
        nativeDeny: true,
        nativeTerminal: true,
      );
      expect(
        await relaunch(afterTerminal),
        NativeLogoutRecoveryResult.complete,
      );
      expect(afterTerminal.steps, afterDeny.steps);
      expect(file.existsSync(), isFalse);
      expect(sent, [prepared.signedRequest]);
    },
  );

  test('confirmed record survives until old credentials settle', () async {
    cleanup.credentialsFinished = false;
    expect(
      await fresh().begin(prepared, dispatchLive: sendLive),
      NativeLogoutRecoveryResult.cleanupPending,
    );
    expect(cleanup.erased, {old});
    expect(journal.durable?.phase, LogoutJournalPhase.confirmed);
    cleanup.credentialsFinished = true;
    expect(await fresh().resume(), NativeLogoutRecoveryResult.complete);
    expect(journal.durable, isNull);
    expect(sent, hasLength(1));
  });

  test('same-isolate re-entry reports busy without queuing work or releasing the old action', () async {
    final nativeEntered = Completer<void>(), nativeDone = Completer<void>();
    final coordinator = fresh();
    final start = coordinator.begin(
      prepared,
      dispatchLive: sendLive,
      denyLiveStorage: (_) async {
        nativeEntered.complete();
        await nativeDone.future;
        return LogoutCleanupStep.superseded;
      },
    );
    await nativeEntered.future;
    final viewStatus = await start.timeout(
      const Duration(milliseconds: 10),
      onTimeout: () => NativeLogoutRecoveryResult.busy,
    );
    expect(viewStatus, NativeLogoutRecoveryResult.busy);
    final recreatedRoot = fresh();
    try {
      expect(await recreatedRoot.resume(), NativeLogoutRecoveryResult.busy);
      expect(
        await recreatedRoot.begin(
          prepared,
          dispatchLive: (_, _) async {
            fail('a busy coordinator cannot dispatch or prepare');
          },
        ),
        NativeLogoutRecoveryResult.busy,
      );
      expect(journal.durable?.phase, LogoutJournalPhase.confirmed);
      expect(cleanup.calls, isEmpty);
      expect(sent, hasLength(1));
    } finally {
      nativeDone.complete();
    }
    expect(await start, NativeLogoutRecoveryResult.superseded);
    final coldProofOnly = NativeLogoutRecovery(
      journal: journal,
      cleanup: _TicketlessColdCleanup(),
    );
    expect(
      await coldProofOnly.resume(),
      NativeLogoutRecoveryResult.cleanupPending,
    );
    expect(sent, hasLength(1));
  });

  test('cleanup with a lost journal clear is idempotent', () async {
    journal.withholdClear = true;
    expect(
      await fresh().begin(prepared, dispatchLive: sendLive),
      NativeLogoutRecoveryResult.cleanupPending,
    );
    expect(cleanup.erased, {old});
    journal.withholdClear = false;
    expect(await fresh().resume(), NativeLogoutRecoveryResult.complete);
    expect(cleanup.erased, {old});
    expect(sent, hasLength(1));
    expect(journal.durable, isNull);
  });
}
