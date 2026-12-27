/// Local coordination for explicit native sign-out. This does not remove a
/// workspace, start on app launch, or provide storage adapters by itself.
library;

import 'dart:convert';

/// The caller obtains this tuple from the authenticated local registration
/// and native workspace admission, not from an API reply or a file path.
/// The incarnation must change whenever storage with this namespace is reused.
typedef LogoutWorkspace = ({
  String owner,
  String install,
  String device,
  int epoch,
  String incarnation,
  String renewalFingerprint,
  String? seedKeyId,
});

enum LogoutJournalPhase { prepared, confirmed }

/// The exact signed request, never a bearer. Kept opaque here and never
/// included in diagnostics. The adapter must not persist it in plaintext.
final class LogoutJournalEntry {
  const LogoutJournalEntry.prepared(this.workspace, this.signedRequest)
    : phase = LogoutJournalPhase.prepared;
  const LogoutJournalEntry._(this.workspace, this.signedRequest, this.phase);

  final LogoutWorkspace workspace;
  final String signedRequest;
  final LogoutJournalPhase phase;

  LogoutJournalEntry _confirmed() => LogoutJournalEntry._(
    workspace,
    signedRequest,
    LogoutJournalPhase.confirmed,
  );

  bool _same(LogoutJournalEntry other) =>
      workspace == other.workspace &&
      phase == other.phase &&
      signedRequest == other.signedRequest;

  @override
  String toString() => 'LogoutJournalEntry(redacted)';
}

/// Dedicated, authenticated, atomic durable journal, independent of the old
/// workspace's wrapping key. Writers must serialize with one another; a
/// mutation succeeds only if the exact expected entry still exists. Return
/// null only for proven absence. A corrupt, unavailable or uncertain read
/// throws. On an uncertain write the caller must wait for a fresh read.
abstract interface class NativeLogoutJournal {
  Future<LogoutJournalEntry?> read();
  Future<bool> prepareIfAbsent(LogoutJournalEntry prepared);
  Future<bool> replaceExact(
    LogoutJournalEntry expected,
    LogoutJournalEntry confirmed,
  );
  Future<bool> clearExact(LogoutJournalEntry confirmed);
}

/// The storage adapter must use dedicated OS-protected, authenticated bytes.
/// CAS compares and replaces atomically and is durable on true. This interface
/// gives the codec no permission to invent a file path or fall back to plain
/// storage. Null is a verified absence; uncertain or unreadable state throws.
abstract interface class ProtectedLogoutJournalCell {
  Future<String?> read();
  Future<bool> compareAndSwap(String? expected, String? replacement);
}

/// Strict codec for the local journal. Only this library can decode a stored
/// confirmed phase or create one after a live 204. The cell is the trust
/// boundary: untrusted migration inputs and server responses are not cells.
final class ProtectedNativeLogoutJournal implements NativeLogoutJournal {
  const ProtectedNativeLogoutJournal(this.cell);
  final ProtectedLogoutJournalCell cell;

  static final _unsafe = RegExp(r'[\x00-\x20\x7f]');
  static bool _id(Object? s) =>
      s is String && s.isNotEmpty && s.length <= 128 && !_unsafe.hasMatch(s);
  static final _fingerprint = RegExp(r'^[0-9a-f]{64}$');
  static final _seedKeyId = RegExp(r'^[0-9a-f]{32}$');
  static bool _epoch(Object? n) => n is int && n >= 0 && n < 9007199254740991;
  static bool _request(Object? s) =>
      s is String && s.isNotEmpty && utf8.encode(s).length <= 4096;

  static String _encode(LogoutJournalEntry e) {
    final w = e.workspace;
    if (!_id(w.owner) ||
        !_id(w.install) ||
        !_id(w.device) ||
        !_epoch(w.epoch) ||
        !_id(w.incarnation) ||
        !_fingerprint.hasMatch(w.renewalFingerprint) ||
        (w.seedKeyId != null && !_seedKeyId.hasMatch(w.seedKeyId!)) ||
        !_request(e.signedRequest)) {
      throw const FormatException('Invalid native sign-out journal');
    }
    return jsonEncode([
      1,
      e.phase.name,
      w.owner,
      w.install,
      w.device,
      w.epoch,
      w.incarnation,
      w.renewalFingerprint,
      w.seedKeyId,
      e.signedRequest,
    ]);
  }

  @override
  Future<LogoutJournalEntry?> read() async {
    final text = await cell.read();
    if (text == null) return null;
    try {
      if (text.length > 26000) throw const FormatException();
      final value = jsonDecode(text);
      if (value is! List ||
          value.length != 10 ||
          value[0] != 1 ||
          !_id(value[2]) ||
          !_id(value[3]) ||
          !_id(value[4]) ||
          !_epoch(value[5]) ||
          !_id(value[6]) ||
          (value[7] is! String || !_fingerprint.hasMatch(value[7] as String)) ||
          (value[8] != null &&
              (value[8] is! String ||
                  !_seedKeyId.hasMatch(value[8] as String))) ||
          !_request(value[9])) {
        throw const FormatException();
      }
      final workspace = (
        owner: value[2] as String,
        install: value[3] as String,
        device: value[4] as String,
        epoch: value[5] as int,
        incarnation: value[6] as String,
        renewalFingerprint: value[7] as String,
        seedKeyId: value[8] as String?,
      );
      final entry = LogoutJournalEntry._(
        workspace,
        value[9] as String,
        LogoutJournalPhase.values.byName(value[1] as String),
      );
      if (_encode(entry) != text) throw const FormatException();
      return entry;
    } catch (_) {
      // Never attach malformed bytes to an error or infer absence.
      throw const FormatException('Invalid native sign-out journal');
    }
  }

  @override
  Future<bool> prepareIfAbsent(LogoutJournalEntry entry) async {
    if (entry.phase != LogoutJournalPhase.prepared) return false;
    return cell.compareAndSwap(null, _encode(entry));
  }

  @override
  Future<bool> replaceExact(
    LogoutJournalEntry expected,
    LogoutJournalEntry confirmed,
  ) async {
    if (expected.phase != LogoutJournalPhase.prepared ||
        !expected._confirmed()._same(confirmed)) {
      return false;
    }
    return cell.compareAndSwap(_encode(expected), _encode(confirmed));
  }

  @override
  Future<bool> clearExact(LogoutJournalEntry confirmed) async {
    if (confirmed.phase != LogoutJournalPhase.confirmed) return false;
    return cell.compareAndSwap(_encode(confirmed), null);
  }
}

enum LogoutCleanupStep { complete, pending, superseded }

/// This is an atomic native workspace boundary, not a check-then-delete Dart
/// callback. It must compare the complete tuple and durably deny that old
/// exact incarnation before any erase, while serializing workspace admission
/// and replacement for the shared namespace. A successor never passes. A
/// completed result must be backed by native readback for this exact attempt;
/// absence of a key/file alone is not completion. Retries are idempotent.
abstract interface class NativeConfirmedLogoutCleanup {
  /// The native implementation reads the complete confirmed record from the
  /// protected journal itself. [expected] is a fence, never proof or authority.
  Future<LogoutCleanupStep> denyThenEraseExact(LogoutWorkspace expected);

  /// Settles old credential disposition under the same protected record; no
  /// fall back to current-enrollment lookup or generic logout/key deletion.
  Future<LogoutCleanupStep> finishCredentialsExact(LogoutWorkspace expected);
}

enum NativeLogoutRecoveryResult {
  noWork,

  /// A stored request has no positive receipt. It may or may not have been
  /// dispatched before the process died. Leave it intact without side effects.
  preparedUnresolved,

  /// This isolate still owns a live operation. Do not queue another action
  /// behind it, dispatch, or treat it as canceled.
  busy,

  /// Server did not return positive confirmation; no local erase was asked.
  unconfirmed,

  /// Positive confirmation but the durable write or native cleanup is pending.
  cleanupPending,

  /// A known newer incarnation was protected; reconciliation is still owed.
  superseded,
  complete,

  /// Journal couldn't be read or another operation owns it; nothing inferred.
  unavailable,
}

final class NativeLogoutRecovery {
  NativeLogoutRecovery({required this.journal, required this.cleanup});

  final NativeLogoutJournal journal;
  final NativeConfirmedLogoutCleanup cleanup;

  static bool _operationOwned = false;

  Future<NativeLogoutRecoveryResult> _serial(
    Future<NativeLogoutRecoveryResult> Function() action,
  ) async {
    if (_operationOwned) return NativeLogoutRecoveryResult.busy;
    _operationOwned = true;
    try {
      return await action();
    } finally {
      _operationOwned = false;
    }
  }

  /// Called only after explicit sign-out (and the counted warning if needed).
  /// The live dispatch and credential effect belong to this call only. A
  /// durable PREPARED record is not evidence that dispatch began or completed.
  Future<NativeLogoutRecoveryResult> begin(
    LogoutJournalEntry prepared, {
    required Future<int> Function(
      LogoutWorkspace expected,
      String signedRequest,
    )
    dispatchLive,
    Future<LogoutCleanupStep> Function(LogoutWorkspace expected)?
    denyLiveStorage,
    Future<LogoutCleanupStep> Function(LogoutWorkspace expected)?
    finishLiveCredentials,
  }) => _serial(() async {
    if (prepared.phase != LogoutJournalPhase.prepared) {
      return NativeLogoutRecoveryResult.unavailable;
    }
    try {
      if (!await journal.prepareIfAbsent(prepared)) {
        return NativeLogoutRecoveryResult.unavailable;
      }
      final stored = await journal.read();
      if (stored == null || !stored._same(prepared)) {
        return NativeLogoutRecoveryResult.unavailable;
      }
    } catch (_) {
      return NativeLogoutRecoveryResult.unavailable;
    }
    try {
      if (await dispatchLive(prepared.workspace, prepared.signedRequest) !=
          204) {
        return NativeLogoutRecoveryResult.unconfirmed;
      }
    } catch (_) {
      return NativeLogoutRecoveryResult.unconfirmed;
    }
    final confirmed = prepared._confirmed();
    try {
      if (!await journal.replaceExact(prepared, confirmed)) {
        return NativeLogoutRecoveryResult.cleanupPending;
      }
    } catch (_) {
      // No native cleanup before durable positive proof is published and read back.
      return NativeLogoutRecoveryResult.cleanupPending;
    }
    return _settleConfirmed(
      confirmed,
      deny: denyLiveStorage ?? cleanup.denyThenEraseExact,
      finish: finishLiveCredentials ?? cleanup.finishCredentialsExact,
    );
  });

  /// Restart does not own network dispatch or live credential authority.
  /// It may only settle an exact, already durably confirmed local record.
  Future<NativeLogoutRecoveryResult> resume() => _serial(_resume);

  Future<NativeLogoutRecoveryResult> _resume() async {
    final LogoutJournalEntry? stored;
    try {
      stored = await journal.read();
    } catch (_) {
      return NativeLogoutRecoveryResult.unavailable;
    }
    if (stored == null) return NativeLogoutRecoveryResult.noWork;
    if (stored.phase == LogoutJournalPhase.prepared) {
      return NativeLogoutRecoveryResult.preparedUnresolved;
    }
    return _settleConfirmed(
      stored,
      deny: cleanup.denyThenEraseExact,
      finish: cleanup.finishCredentialsExact,
    );
  }

  Future<NativeLogoutRecoveryResult> _settleConfirmed(
    LogoutJournalEntry confirmed, {
    required Future<LogoutCleanupStep> Function(LogoutWorkspace) deny,
    required Future<LogoutCleanupStep> Function(LogoutWorkspace) finish,
  }) async {
    if (confirmed.phase != LogoutJournalPhase.confirmed) {
      return NativeLogoutRecoveryResult.unavailable;
    }
    try {
      final durable = await journal.read();
      if (durable == null || !durable._same(confirmed)) {
        return NativeLogoutRecoveryResult.cleanupPending;
      }
      switch (await deny(durable.workspace)) {
        case LogoutCleanupStep.superseded:
          return NativeLogoutRecoveryResult.superseded;
        case LogoutCleanupStep.pending:
          return NativeLogoutRecoveryResult.cleanupPending;
        case LogoutCleanupStep.complete:
          switch (await finish(durable.workspace)) {
            case LogoutCleanupStep.superseded:
              return NativeLogoutRecoveryResult.superseded;
            case LogoutCleanupStep.pending:
              return NativeLogoutRecoveryResult.cleanupPending;
            case LogoutCleanupStep.complete:
              return await journal.clearExact(durable)
                  ? NativeLogoutRecoveryResult.complete
                  : NativeLogoutRecoveryResult.cleanupPending;
          }
      }
    } catch (_) {
      return NativeLogoutRecoveryResult.cleanupPending;
    }
  }
}
