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
  NativeLogoutRecovery({
    required this.journal,
    required this.cleanup,
    required this.sendExact,
    this.onConfirmed,
  });

  final NativeLogoutJournal journal;
  final NativeConfirmedLogoutCleanup cleanup;

  /// Presentation only. Hide/fence the exact old mount on positive proof,
  /// before any possibly slow local step. Repeated proof is idempotent.
  final void Function(LogoutWorkspace exactOldWorkspace)? onConfirmed;

  void _signalConfirmed(LogoutWorkspace old) {
    try {
      onConfirmed?.call(old);
    } catch (_) {
      /* pending result remains visible */
    }
  }

  /// The client submits only the exact stored operation to its own signed
  /// logout endpoint. It must not fetch a new challenge or turn 401 into 204.
  final Future<int> Function(LogoutWorkspace expected, String signedRequest)
  sendExact;

  static Future<void> _operations = Future.value();
  Future<NativeLogoutRecoveryResult> _serial(
    Future<NativeLogoutRecoveryResult> Function() action,
  ) {
    final run = _operations.then((_) => action());
    _operations = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  /// Called only after explicit sign-out (and the counted warning if needed).
  /// It never adopts another operation on a race or an uncertain write.
  Future<NativeLogoutRecoveryResult> begin(LogoutJournalEntry prepared) =>
      _serial(() => _begin(prepared));

  Future<NativeLogoutRecoveryResult> _begin(LogoutJournalEntry prepared) async {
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
      return await _continue(stored);
    } catch (_) {
      return NativeLogoutRecoveryResult.unavailable;
    }
  }

  /// On restart, replay only the exact durable operation. A stored confirmed
  /// entry can resume its local step without asking the server a second time.
  Future<NativeLogoutRecoveryResult> resume() => _serial(_resume);

  Future<NativeLogoutRecoveryResult> _resume() async {
    final LogoutJournalEntry? stored;
    try {
      stored = await journal.read();
    } catch (_) {
      return NativeLogoutRecoveryResult.unavailable;
    }
    if (stored == null) return NativeLogoutRecoveryResult.noWork;
    return await _continue(stored);
  }

  Future<NativeLogoutRecoveryResult> _continue(LogoutJournalEntry entry) async {
    var confirmed = entry;
    if (entry.phase == LogoutJournalPhase.prepared) {
      try {
        if (await sendExact(entry.workspace, entry.signedRequest) != 204) {
          return NativeLogoutRecoveryResult.unconfirmed;
        }
      } catch (_) {
        return NativeLogoutRecoveryResult.unconfirmed;
      }
      _signalConfirmed(entry.workspace);
      confirmed = entry._confirmed();
      try {
        if (!await journal.replaceExact(entry, confirmed)) {
          return NativeLogoutRecoveryResult.cleanupPending;
        }
      } catch (_) {
        // Positive remote result is still distinct from refusal, but no erase
        // before durable positive proof is published and confirmed on readback.
        return NativeLogoutRecoveryResult.cleanupPending;
      }
    } else {
      _signalConfirmed(entry.workspace);
    }
    try {
      final durable = await journal.read();
      if (durable == null || !durable._same(confirmed)) {
        return NativeLogoutRecoveryResult.cleanupPending;
      }
      switch (await cleanup.denyThenEraseExact(durable.workspace)) {
        case LogoutCleanupStep.superseded:
          return NativeLogoutRecoveryResult.superseded;
        case LogoutCleanupStep.pending:
          return NativeLogoutRecoveryResult.cleanupPending;
        case LogoutCleanupStep.complete:
          switch (await cleanup.finishCredentialsExact(durable.workspace)) {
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
