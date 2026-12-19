import 'workspace_edit_journal.dart';
import 'workspace_sync_pause.dart';

/// The durable owner/epoch store owns persistence. Acknowledgment must compare
/// the exact operation, so an old response cannot erase a newer local edit.
abstract interface class WorkspaceSyncStore {
  String get scope;
  List<WorkspaceEdit> pending();
  void mergeRemote(Iterable<WorkspaceEdit> edits);
  void acknowledge(WorkspaceEdit edit);
}

/// Optional: stores that can merge the winners and acknowledge the exact edit
/// in one durable transaction. The pump prefers it, so a crash cannot split them.
abstract interface class AtomicWorkspaceSyncStore
    implements WorkspaceSyncStore {
  void confirm(Iterable<WorkspaceEdit> winners, WorkspaceEdit edit);
}

/// Server accepts stable edit-time stamps, not retry-arrival timestamps. A
/// confirmed result includes the authoritative winner, whether ours or newer.
abstract interface class WorkspaceSyncTransport {
  Future<List<WorkspaceEdit>> submit(String scope, WorkspaceEdit edit);
}

/// Finite, single-flight draining of already durable metadata intent. Caller
/// nudges on unlock/reconnect/local write; failure leaves the intent untouched.
/// This is not a seed-import queue or an authorization grant.
final class WorkspaceSyncPump {
  WorkspaceSyncPump(
    this.store,
    this.transport, {
    required this.admitted,
    this.revisions,
  });

  /// Current opaque revisions, recorded when an operation is parked.
  final WorkspaceRevisions Function()? revisions;
  final WorkspaceSyncStore store;
  final WorkspaceSyncTransport transport;
  final bool Function(String scope) admitted;
  Future<void>? _flight;
  int _generation = 0;
  void stop() => _generation++;

  Future<void> stopAndDrain() {
    stop();
    return _flight ?? Future.value();
  }

  Future<void> nudge() =>
      _flight ??= _drain().whenComplete(() => _flight = null);

  Future<void> _drain() async {
    final scope = store.scope, generation = _generation;
    // Bounded work per nudge. Remaining records stay durable for the next one.
    for (var count = 0; count < 100; count++) {
      if (generation != _generation ||
          !admitted(scope) ||
          store.scope != scope) {
        return;
      }
      final List<WorkspaceEdit> pending;
      try {
        final st = store;
        pending = st is PausableWorkspaceSyncStore
            ? (st as PausableWorkspaceSyncStore).eligiblePending()
            : store.pending();
      } catch (_) {
        return; // Locked or closed store: intent stays durable for the next nudge.
      }
      if (pending.isEmpty) return;
      final edit = pending.first; // eligible only: paused ops are excluded
      try {
        final winners = await transport.submit(scope, edit);
        if (generation != _generation ||
            !admitted(scope) ||
            store.scope != scope) {
          return;
        }
        // A malformed or absent winner never counts as confirmation.
        if (!winners.any(
          (e) =>
              e.ownerId == edit.ownerId &&
              e.entryId == edit.entryId &&
              e.incarnation == edit.incarnation &&
              e.field == edit.field &&
              e.stamp.compareTo(edit.stamp) >= 0,
        )) {
          return;
        }
        final s = store;
        if (s is AtomicWorkspaceSyncStore) {
          s.confirm(winners, edit);
        } else {
          store.mergeRemote(winners);
          store.acknowledge(edit);
        }
      } on WorkspaceTransportException catch (e) {
        final cause = e.pause;
        final st = store, rev = revisions;
        if (cause == null || st is! PausableWorkspaceSyncStore || rev == null) {
          return; // Backoff case, or nothing able to park: stop this drain.
        }
        try {
          // Park only this exact operation, then continue with unrelated edits.
          (st as PausableWorkspaceSyncStore).pause(edit, cause, rev());
        } catch (_) {
          return;
        }
      } catch (_) {
        return;
      }
    }
  }
}
