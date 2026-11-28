import 'workspace_edit_journal.dart';

/// Why one pending operation is parked. The pending edit itself is never
/// changed, discarded or re-stamped by a pause.
enum WorkspacePauseCause {
  /// Needs a renewed session. Re-armed when the session revision changes.
  session,

  /// Current authority or incarnation was refused. Re-armed when a fresh
  /// authorized bootstrap changes the bootstrap revision.
  authority,

  /// The edit names a tag the server has no definition for. Tag membership sync
  /// does not create or rename tags, so this waits for a bootstrap whose
  /// effective tag definitions changed. Never auto-creates a tag.
  tagMissing,

  /// The server refused the request shape. Re-armed only by a client revision
  /// change. A new local edit is a new operation and is eligible by itself.
  schema,

  /// The failure was not mapped by the server error contract. Parked until
  /// any of session, bootstrap or client revision changes. No guessing.
  unclassified,
}

/// Opaque revision markers the caller owns. A pause records the values current
/// when it started; it re-arms when a value the cause watches has changed.
/// There are no timers: freshness is never inferred from elapsed time.
final class WorkspaceRevisions {
  const WorkspaceRevisions({
    required this.session,
    required this.bootstrap,
    required this.client,
  });
  final String session, bootstrap, client;
  Map<String, Object?> toJson() => {
    'session': session,
    'bootstrap': bootstrap,
    'client': client,
  };
  static bool _ok(String s) => s.isNotEmpty && s.length <= 128;
  bool get valid => _ok(session) && _ok(bootstrap) && _ok(client);
  @override
  String toString() => 'WorkspaceRevisions(redacted)';
}

const watchedRevisions = {
  WorkspacePauseCause.session: ['session'],
  WorkspacePauseCause.authority: ['bootstrap'],
  WorkspacePauseCause.tagMissing: ['bootstrap'],
  WorkspacePauseCause.schema: ['client'],
  WorkspacePauseCause.unclassified: ['session', 'bootstrap', 'client'],
};

/// Optional store capability used by the pump. Eligible work excludes the
/// exact paused operations; a newer operation on the same field is eligible.
abstract interface class PausableWorkspaceSyncStore {
  List<WorkspaceEdit> eligiblePending();
  void pause(
    WorkspaceEdit edit,
    WorkspacePauseCause cause,
    WorkspaceRevisions at,
  );
}

enum WorkspaceTransportFailure {
  /// Offline, timeout, 408, 425, 429, 5xx: bounded backoff, no pause.
  retryable,

  /// Not accepted for now. The edit stays pending, unacknowledged and parked.
  rejected,

  /// The reply was not the agreed shape. Never trusted, never acknowledged.
  malformedReply,

  /// Refused locally before any request: scope, field or authority mismatch.
  refusedLocally,
}

final class WorkspaceTransportException implements Exception {
  const WorkspaceTransportException(this.kind, [this.status, this.pause]);
  final WorkspaceTransportFailure kind;
  final int? status;

  /// Non-null means: park this exact operation for this cause instead of
  /// retrying it. Null on [retryable] means bounded backoff applies.
  final WorkspacePauseCause? pause;
  @override
  String toString() => 'WorkspaceTransportException($kind, $status)';
}
