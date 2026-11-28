import 'dart:async';

/// Sign-out ordering for unsynced keys. This is only the controller and the
/// port it drives. It does not stage, seal, discard or log out anything itself:
/// every effect belongs to the native staging vault behind [SignOutCustodyPort].
/// Tests against a fake port prove this ordering, not native security. Unmounted.
///
/// Contract (primary, relayed by main): (1) capture stops admission, pauses
/// upload, fences in-flight accepts and snapshots the unsynced count and
/// revision; (2) if count > 0 ask Keep / Discard / Cancel; Cancel resumes with
/// no network logout; (3) commit against the captured revision, re-prompt if it
/// moved; (4) persist the local signed-out state and the owed remote logout
/// before the remote attempt, and a network failure never reopens the workspace.

/// Count and revision of unsynced staged keys at capture time. No names, no
/// seed material.
final class UnsyncedCapture {
  const UnsyncedCapture({required this.count, required this.revision});
  final int count;
  final String revision;
}

enum KeyDisposition { keep, discard, none }

enum CommitStatus {
  /// The disposition was applied against the captured revision.
  committed,

  /// New staged keys appeared; nothing was applied. [CommitResult.recapture]
  /// holds the fresh capture to ask about.
  revisionChanged,
}

final class CommitResult {
  const CommitResult.committed({this.cleanupIncomplete = false})
    : status = CommitStatus.committed,
      recapture = null;
  const CommitResult.revisionChanged(UnsyncedCapture this.recapture)
    : status = CommitStatus.revisionChanged,
      cleanupIncomplete = false;
  final CommitStatus status;
  final UnsyncedCapture? recapture;

  /// Discard made the staging key unavailable, but ciphertext cleanup is still
  /// pending. Reported truthfully, never hidden.
  final bool cleanupIncomplete;
}

abstract interface class SignOutCustodyPort {
  /// Stops admission and fences. Throws if it cannot, with nothing changed.
  Future<UnsyncedCapture> capture();

  /// Cancel path: fence-safe revalidation, then resume normal operation.
  Future<void> resume(UnsyncedCapture capture);

  /// Atomically commits disposition, local signed-out and exact remote-logout
  /// owed intent in the native durable journal against this captured revision.
  /// A crash after success cannot lose revocation intent.
  /// Provisioned custody and caches are purged independently of the choice.
  Future<CommitResult> commit(
    UnsyncedCapture capture,
    KeyDisposition disposition,
  );

  /// Idempotently verifies or recovers the logout intent already atomically
  /// persisted by commit. Never the first persistence of that intent.
  Future<void> persistLogoutOwed();

  /// One remote revocation attempt. True only when the server confirmed.
  Future<bool> attemptRemoteLogout();
}

sealed class SignOutState {
  const SignOutState();
}

final class SignOutIdle extends SignOutState {
  const SignOutIdle();
}

final class SignOutBusy extends SignOutState {
  const SignOutBusy();
}

/// Waiting for Keep / Discard / Cancel. [count] is the number to show.
final class SignOutNeedsChoice extends SignOutState {
  const SignOutNeedsChoice(this.count, {this.changed = false});
  final int count;

  /// True when the count moved after an earlier answer, so the person is asked
  /// again with the new count.
  final bool changed;
}

final class SignOutCancelled extends SignOutState {
  const SignOutCancelled();
}

/// Nothing was applied and the outcome of the failed step is not known to be
/// safe to repeat blindly. Call [SignOutController.start] again to recapture.
final class SignOutFailed extends SignOutState {
  const SignOutFailed(this.step);
  final String step;
}

final class SignOutDone extends SignOutState {
  const SignOutDone({
    required this.serverConfirmed,
    required this.cleanupIncomplete,
    required this.disposition,
  });

  /// False means: signed out on this device, server sign-out not confirmed.
  final bool serverConfirmed;
  final bool cleanupIncomplete;
  final KeyDisposition disposition;
}

/// Single-flight. A tap while work is in progress is ignored.
final class SignOutController {
  SignOutController(this.port);
  final SignOutCustodyPort port;
  SignOutState _state = const SignOutIdle();
  SignOutState get state => _state;
  UnsyncedCapture? _capture;
  bool _busy = false;
  final _changes = StreamController<SignOutState>.broadcast(sync: true);
  Stream<SignOutState> get changes => _changes.stream;

  void _set(SignOutState s) {
    _state = s;
    _changes.add(s);
  }

  Future<void> start() async {
    if (_busy || _state is SignOutNeedsChoice || _state is SignOutDone) return;
    _busy = true;
    _set(const SignOutBusy());
    try {
      final UnsyncedCapture c;
      try {
        c = await port.capture();
      } catch (_) {
        _set(const SignOutFailed('capture'));
        return;
      }
      _capture = c;
      if (c.count > 0) {
        _set(SignOutNeedsChoice(c.count));
        return;
      }
      await _finish(KeyDisposition.none);
    } finally {
      _busy = false;
    }
  }

  /// Keep or discard, after [SignOutNeedsChoice].
  Future<void> choose(KeyDisposition d) async {
    if (_busy || _state is! SignOutNeedsChoice || d == KeyDisposition.none) {
      return;
    }
    _busy = true;
    try {
      _set(const SignOutBusy());
      await _finish(d);
    } finally {
      _busy = false;
    }
  }

  /// Dialog dismissal and Cancel both land here: sign-out is not forced.
  /// Resumes the fenced vault; no logout, no custody change.
  Future<void> cancel() async {
    if (_busy || _state is! SignOutNeedsChoice) return;
    _busy = true;
    try {
      _set(const SignOutBusy());
      try {
        await port.resume(_capture!);
      } catch (_) {
        // Still fenced: the vault stays closed rather than half-resumed.
        _set(const SignOutFailed('resume'));
        return;
      }
      _capture = null;
      _set(const SignOutCancelled());
    } finally {
      _busy = false;
    }
  }

  Future<void> _finish(KeyDisposition d) async {
    final c = _capture!;
    final CommitResult r;
    try {
      r = await port.commit(c, d);
    } catch (_) {
      // Unknown outcome: never assume nothing happened. Recapture to learn it.
      _capture = null;
      _set(const SignOutFailed('commit'));
      return;
    }
    if (r.status == CommitStatus.revisionChanged) {
      final next = r.recapture;
      if (next == null) {
        _capture = null;
        _set(const SignOutFailed('commit'));
        return;
      }
      _capture = next;
      _set(SignOutNeedsChoice(next.count, changed: true));
      return;
    }
    try {
      await port.persistLogoutOwed();
    } catch (_) {
      // Custody already committed. Without the durable intent we do not try a
      // remote call; the caller must see that sign-out is incomplete.
      _set(const SignOutFailed('logoutIntent'));
      return;
    }
    var confirmed = false;
    try {
      confirmed = await port.attemptRemoteLogout();
    } catch (_) {
      confirmed = false;
    }
    _set(
      SignOutDone(
        serverConfirmed: confirmed,
        cleanupIncomplete: r.cleanupIncomplete,
        disposition: d,
      ),
    );
  }

  void dispose() => _changes.close();
}

/// User-facing words. Kept next to the controller so tests pin them.
abstract final class SignOutCopy {
  static String title(int count) =>
      count == 1 ? 'Keep 1 unsynced key?' : 'Keep $count unsynced keys?';
  static const body =
      'These keys have not reached your account yet. Keep them encrypted on '
      'this device and they will be available again when you sign back in to '
      'the same account. Discard them and they are lost for good.';
  static const keep = 'Keep encrypted on this device';
  static const discard = 'Discard keys';
  static const cancel = 'Cancel';
  static const localOnly =
      'Signed out on this device. Server sign-out is not confirmed yet.';
}
