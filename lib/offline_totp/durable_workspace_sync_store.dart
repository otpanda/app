import 'dart:convert';

import 'durable_workspace_edits.dart';
import 'native_workspace_snapshot.dart';
import 'workspace_edit_journal.dart';
import 'workspace_sync_pump.dart';

/// Durable [WorkspaceSyncStore] for label, account, pin and tag-membership
/// edits. Every record lives in the encrypted workspace database, so a pending
/// edit survives an app restart or process death with its original edit stamp.
///
/// Scope is the authenticated owner, install and epoch of the open database.
/// Conflicts are per field and silent: the later stamp wins. This lane carries
/// no deletion and no seed material, so an edit to the `deleted` field is
/// refused locally and when it arrives as a remote winner. Deletion and
/// recreation are a separate design.
final class DurableWorkspaceSyncStore implements AtomicWorkspaceSyncStore {
  DurableWorkspaceSyncStore(this.edits, {this.crashPoint});
  final DurableWorkspaceEdits edits;

  /// Test hook, called inside the open transaction just before it would commit.
  /// Null in production.
  final void Function(String point)? crashPoint;

  @override
  String get scope {
    final db = edits.database;
    return jsonEncode([db.owner, db.install, db.epoch]);
  }

  static void _metadataOnly(Iterable<WorkspaceEdit> batch) {
    if (batch.any((e) => e.field == 'deleted')) {
      throw const FormatException('Deletion is outside the metadata outbox');
    }
  }

  /// Commits the optimistic UI snapshot and the pending intent together.
  void applyLocal(NativeWorkspaceSnapshot snapshot, Iterable<WorkspaceEdit> e) {
    final batch = e.toList();
    _metadataOnly(batch);
    edits.applyLocal(
      snapshot,
      batch,
      beforeCommit: () {
        crashPoint?.call('local-before-commit');
      },
    );
  }

  @override
  List<WorkspaceEdit> pending() => edits.read().pending;

  @override
  void mergeRemote(Iterable<WorkspaceEdit> winners) {
    final batch = winners.toList();
    _metadataOnly(batch);
    edits.mergeRemote(batch);
  }

  @override
  void acknowledge(WorkspaceEdit edit) => edits.acknowledge(edit);

  /// Winner merge and exact-operation acknowledgment in one transaction, so a
  /// crash between them cannot leave a merged winner with a stale pending copy.
  @override
  void confirm(Iterable<WorkspaceEdit> winners, WorkspaceEdit edit) {
    final batch = winners.toList();
    _metadataOnly(batch);
    edits.mergeAndAcknowledge(
      batch,
      edit,
      beforeCommit: () {
        crashPoint?.call('confirm-before-commit');
      },
    );
  }

  @override
  String toString() => 'DurableWorkspaceSyncStore(redacted)';
}
