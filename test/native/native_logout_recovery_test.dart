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

  @override
  Future<LogoutJournalEntry?> read() async {
    if (unavailable) throw StateError('unreadable test store');
    return durable;
  }

  @override
  Future<bool> prepareIfAbsent(LogoutJournalEntry prepared) async {
    if (durable != null) return false;
    durable = prepared;
    return true;
  }

  @override
  Future<bool> replaceExact(
    LogoutJournalEntry expected,
    LogoutJournalEntry confirmed,
  ) async {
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

void main() {
  late _Journal journal;
  late _Cleanup cleanup;
  late List<String> sent;
  late int code;
  late bool droppedReply;

  NativeLogoutRecovery fresh() => NativeLogoutRecovery(
    journal: journal,
    cleanup: cleanup,
    sendExact: (scope, s) async {
      expect(scope, journal.durable?.workspace);
      expect(journal.durable?.signedRequest, s, reason: 'persist before send');
      sent.add(s);
      if (droppedReply) throw StateError('reply lost');
      return code;
    },
  );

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
      await fresh().begin(prepared),
      NativeLogoutRecoveryResult.unconfirmed,
    );
    expect(journal.durable?.phase, LogoutJournalPhase.prepared);
    expect(cleanup.calls, isEmpty);
  });

  test(
    'after a lost reply a fresh coordinator submits the same operation',
    () async {
      droppedReply = true;
      expect(
        await fresh().begin(prepared),
        NativeLogoutRecoveryResult.unconfirmed,
      );
      expect(cleanup.calls, isEmpty);
      droppedReply = false;
      expect(await fresh().resume(), NativeLogoutRecoveryResult.complete);
      expect(sent, [prepared.signedRequest, prepared.signedRequest]);
      expect(cleanup.erased, {old});
      expect(journal.durable, isNull);
    },
  );

  test('an unpersisted 204 is not erase authority', () async {
    journal.withholdPublication = true;
    expect(
      await fresh().begin(prepared),
      NativeLogoutRecoveryResult.cleanupPending,
    );
    expect(journal.durable?.phase, LogoutJournalPhase.prepared);
    expect(cleanup.calls, isEmpty);
    journal.withholdPublication = false;
    expect(await fresh().resume(), NativeLogoutRecoveryResult.complete);
    expect(sent, hasLength(2));
  });

  test(
    'durably confirmed operation resumes local cleanup without resending',
    () async {
      cleanup.finish = false;
      expect(
        await fresh().begin(prepared),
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
    'a fresh incarnation of the same registration is never erased',
    () async {
      droppedReply = true;
      await fresh().begin(prepared);
      cleanup.current = newer;
      droppedReply = false;
      expect(await fresh().resume(), NativeLogoutRecoveryResult.superseded);
      expect(cleanup.calls, [old]);
      expect(cleanup.denied, isEmpty);
      expect(cleanup.erased, isEmpty);
      expect(journal.durable?.phase, LogoutJournalPhase.confirmed);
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
        sendExact: (scope, value) async {
          expect(scope, old);
          sent.add(value);
          return 204;
        },
      );
      cleanup.finish = false;
      expect(
        await reopen().begin(prepared),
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
      sendExact: (_, _) async => throw StateError('must not dispatch'),
    );
    expect(await coord.resume(), NativeLogoutRecoveryResult.unavailable);
    expect(await coord.begin(prepared), NativeLogoutRecoveryResult.unavailable);
    expect(cleanup.calls, isEmpty);
    expect(file.readAsStringSync(), 'incomplete synthetic record');
  });

  test('presentation learns positive proof even if durable publication is withheld', () async {
    final confirmed = <LogoutWorkspace>[];
    journal.withholdPublication = true;
    final flow = NativeLogoutRecovery(
      journal: journal,
      cleanup: cleanup,
      sendExact: (_, _) async => 204,
      onConfirmed: (scope) {
        expect(journal.durable?.phase, LogoutJournalPhase.prepared);
        confirmed.add(scope);
      },
    );
    expect(
      await flow.begin(prepared),
      NativeLogoutRecoveryResult.cleanupPending,
    );
    expect(confirmed, [old]);
    expect(cleanup.calls, isEmpty);
  });

  test('confirmed record survives until old credentials settle', () async {
    cleanup.credentialsFinished = false;
    expect(
      await fresh().begin(prepared),
      NativeLogoutRecoveryResult.cleanupPending,
    );
    expect(cleanup.erased, {old});
    expect(journal.durable?.phase, LogoutJournalPhase.confirmed);
    cleanup.credentialsFinished = true;
    expect(await fresh().resume(), NativeLogoutRecoveryResult.complete);
    expect(journal.durable, isNull);
    expect(sent, hasLength(1));
  });

  test(
    'overlapping begin and resume serialize the exact request and finish',
    () async {
      final sentOnce = Completer<void>(), allowReply = Completer<void>();
      final coordinator = NativeLogoutRecovery(
        journal: journal,
        cleanup: cleanup,
        sendExact: (scope, value) async {
          sent.add(value);
          sentOnce.complete();
          await allowReply.future;
          return 204;
        },
      );
      final start = coordinator.begin(prepared);
      await sentOnce.future;
      final recovering = coordinator.resume();
      allowReply.complete();
      expect(await start, NativeLogoutRecoveryResult.complete);
      expect(await recovering, NativeLogoutRecoveryResult.noWork);
      expect(sent, hasLength(1));
      expect(cleanup.calls, [old]);
    },
  );

  test('cleanup with a lost journal clear is idempotent', () async {
    journal.withholdClear = true;
    expect(
      await fresh().begin(prepared),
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
