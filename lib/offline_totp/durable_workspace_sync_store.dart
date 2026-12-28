import 'dart:convert';

import '../session_contract.dart';
import 'durable_workspace_edits.dart';
import 'native_workspace_snapshot.dart';
import 'workspace_bootstrap.dart';
import 'workspace_edit_journal.dart';
import 'workspace_sync_pause.dart';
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
final class DurableWorkspaceSyncStore
    implements AtomicWorkspaceSyncStore, PausableWorkspaceSyncStore {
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

  /// Called after server winners were merged or the organization document was
  /// replaced, so the view can be rebuilt from the journal. Never throws into
  /// the caller. Null in tests that do not need it.
  void Function()? onMerged;

  void _merged() {
    try {
      onMerged?.call();
    } catch (_) {}
  }

  /// The snapshot and organization document with every latest journal value
  /// applied: server winners and still-pending local edits alike (the later
  /// stamp already won inside the journal). Pure; nothing is written.
  ({NativeWorkspaceSnapshot snapshot, Map<String, Object?>? organization})
  project(NativeWorkspaceSnapshot snap) {
    final journal = edits.read(), inc = incarnations();
    final entries = [
      for (final e in snap.entries)
        if (!e.manage || inc[e.id] == null)
          e
        else
          _project(e, journal, inc[e.id]!),
    ];
    final next = NativeWorkspaceSnapshot(
      ownerId: snap.ownerId,
      installId: snap.installId,
      epoch: snap.epoch,
      savedAtMs: snap.savedAtMs,
      entries: entries,
      codes: snap.codes,
      sources: snap.sources,
      unassigned: snap.unassigned,
    );
    final saved = organization();
    if (saved == null) return (snapshot: next, organization: null);
    final tags = [
      for (final t in (saved['tags'] as List? ?? const []))
        if (t is Map && t['id'] is String) t['id'] as String,
    ];
    final rows = <String, Map<String, Object?>>{
      for (final e in (saved['entries'] as List? ?? const []))
        if (e is Map && e['entryId'] is String)
          e['entryId'] as String: {
            'entryId': e['entryId'],
            'pinned': e['pinned'] == true,
            'tagIds': [
              for (final t in (e['tagIds'] as List? ?? const []))
                if (t is String) t,
            ],
          },
    };
    for (final e in snap.entries) {
      final i = inc[e.id];
      if (!e.manage || i == null) continue;
      final pinned = journal.value(e.id, i, 'pinned');
      final row =
          rows[e.id] ??
          {'entryId': e.id, 'pinned': false, 'tagIds': <String>[]};
      if (pinned is bool) row['pinned'] = pinned;
      final ids = (row['tagIds'] as List).cast<String>().toList();
      for (final t in tags) {
        final v = journal.value(e.id, i, 'tag/$t');
        if (v is! bool) continue;
        ids.remove(t);
        if (v) ids.add(t);
      }
      row['tagIds'] = ids;
      if (row['pinned'] == true || ids.isNotEmpty || rows.containsKey(e.id)) {
        rows[e.id] = row;
      }
    }
    return (
      snapshot: next,
      organization: {...saved, 'entries': rows.values.toList()},
    );
  }

  static ManagedEntry _project(
    ManagedEntry e,
    WorkspaceEditJournal journal,
    String incarnation,
  ) {
    final label = journal.value(e.id, incarnation, 'label');
    final account = journal.value(e.id, incarnation, 'account');
    return e.withText(
      service: label is String && label.isNotEmpty ? label : null,
      account: account is String ? account : null,
    );
  }

  /// Writes a projection from [project] in one transaction.
  void commitProjection(
    NativeWorkspaceSnapshot snapshot,
    Map<String, Object?>? organization,
  ) {
    final db = edits.database;
    db.transaction(() {
      db.put('snapshot', 'ui', snapshot.toJson());
      if (organization != null) {
        db.put('syncState', 'organization', organization);
      }
    });
  }

  /// Commits the optimistic UI snapshot and the pending intent together.
  void applyLocal(
    NativeWorkspaceSnapshot snapshot,
    Iterable<WorkspaceEdit> e, {
    void Function()? alsoInTransaction,
  }) {
    final batch = e.toList();
    _metadataOnly(batch);
    edits.applyLocal(
      snapshot,
      batch,
      beforeCommit: () {
        alsoInTransaction?.call();
        crashPoint?.call('local-before-commit');
      },
    );
  }

  /// Drops one entry from the stored snapshot and its incarnation, after the
  /// server confirmed the deletion. Codes for that entry go with it.
  ///
  /// The rebuild that follows a confirmed delete reads the server, and on a
  /// flaky link that read fails; without this the entry stayed in the stored
  /// snapshot and came back into Codes until the next admission (app#723
  /// review). Returns whether the entry was there to drop.
  bool forgetEntry(String entryId) {
    final db = edits.database;
    return db.transaction(() {
      final row = db.read('snapshot', 'ui');
      if (row == null) return false;
      final NativeWorkspaceSnapshot stored;
      try {
        stored = NativeWorkspaceSnapshot.fromJson(row);
      } catch (_) {
        return false;
      }
      if (!stored.entries.any((e) => e.id == entryId)) return false;
      db.put(
        'snapshot',
        'ui',
        NativeWorkspaceSnapshot(
          ownerId: stored.ownerId,
          installId: stored.installId,
          epoch: stored.epoch,
          savedAtMs: stored.savedAtMs,
          entries: stored.entries.where((e) => e.id != entryId),
          codes: stored.codes.where((c) => c.entryId != entryId),
          sources: stored.sources,
          unassigned: stored.unassigned,
        ).toJson(),
      );
      // The incarnation goes too, so a key made again later is never confused
      // with the one that was deleted.
      final bootstrap = db.read('syncState', 'bootstrap');
      final incarnations = bootstrap?['incarnations'];
      if (bootstrap != null &&
          incarnations is Map &&
          incarnations.containsKey(entryId)) {
        db.put('syncState', 'bootstrap', {
          ...bootstrap,
          'incarnations': {...incarnations}..remove(entryId),
        });
      }
      return true;
    });
  }

  /// Records the server-issued incarnations and merges owned-entry winners.
  /// Shared entries are not in [bootstrap] (dropped at parse time).
  void applyBootstrap(WorkspaceBootstrap bootstrap) {
    final db = edits.database;
    db.transaction(
      () => db.put('syncState', 'bootstrap', {
        'revision': bootstrap.revision,
        'incarnations': {
          for (final e in bootstrap.owned) e.entryId: e.incarnation,
        },
      }),
    );
    final winners = [for (final e in bootstrap.owned) ...e.winners];
    if (winners.isNotEmpty) mergeRemote(winners);
    dropEditsForDeletedEntries(bootstrap);
    _merged();
  }

  /// Delete wins. The bootstrap lists every owned entry, so an entry that is
  /// missing (deleted somewhere else) or has a different incarnation (deleted
  /// and made again) can no longer take an offline edit. Those pending edits
  /// are discarded for good instead of waiting forever. Returns how many.
  int dropEditsForDeletedEntries(WorkspaceBootstrap bootstrap) {
    var dropped = 0;
    for (final e in edits.read().pending) {
      if (e.field == 'deleted') continue;
      if (bootstrap.ownedEntry(e.entryId)?.incarnation == e.incarnation) {
        continue;
      }
      edits.acknowledge(e);
      edits.database.transaction(
        () => edits.database.remove('syncState', _pauseId(e)),
      );
      dropped++;
    }
    return dropped;
  }

  /// Keeps the last organization document (pins and tags) for the entries in
  /// [keepEntryIds] only. Ranking and everything else is not kept.
  void saveOrganization(Map<String, Object?> doc, Set<String> keepEntryIds) {
    final tags = doc['tags'],
        entries = doc['entries'],
        revision = doc['revision'];
    if (revision is! int || tags is! List || entries is! List) {
      throw const FormatException('Invalid organization document');
    }
    final db = edits.database;
    db.transaction(
      () => db.put('syncState', 'organization', {
        'revision': revision,
        'tags': [
          for (final t in tags)
            if (t is Map && t['id'] is String && t['label'] is String)
              {'id': t['id'], 'label': t['label']},
        ],
        'entries': [
          for (final e in entries)
            if (e is Map &&
                e['entryId'] is String &&
                keepEntryIds.contains(e['entryId']) &&
                e['pinned'] is bool &&
                e['tagIds'] is List)
              {
                'entryId': e['entryId'],
                'pinned': e['pinned'],
                'tagIds': [
                  for (final id in e['tagIds'] as List)
                    if (id is String) id,
                ],
              },
        ],
      }),
    );
  }

  /// Writes an already validated organization record. Call it only inside
  /// [applyLocal]'s `alsoInTransaction`, so it commits with the queued edit.
  void putOrganizationRecord(Map<String, Object?> record) =>
      edits.database.put('syncState', 'organization', record);

  /// The last saved organization document, or null if none was saved.
  Map<String, Object?>? organization() =>
      edits.database.read('syncState', 'organization');

  /// Entry id to server incarnation from the last bootstrap, empty if none.
  Map<String, String> incarnations() {
    final row = edits.database.read('syncState', 'bootstrap');
    final raw = row?['incarnations'];
    if (raw is! Map) return const {};
    return {
      for (final e in raw.entries)
        if (e.key is String && e.value is String)
          e.key as String: e.value as String,
    };
  }

  @override
  List<WorkspaceEdit> pending() => edits.read().pending;

  @override
  void mergeRemote(Iterable<WorkspaceEdit> winners) {
    final batch = winners.toList();
    _metadataOnly(batch);
    edits.mergeRemote(batch);
    _merged();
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
    _merged();
  }

  // Pause records live in the encrypted workspace database (syncState kind),
  // keyed by the pending field key. A pause names the exact operation stamp, so
  // a newer local edit on the same field is never held by an older pause.
  static String _pauseId(WorkspaceEdit e) =>
      'pause:${jsonEncode([e.entryId, e.incarnation, e.field])}';

  static bool _same(Map<String, Object?> p, WorkspaceEdit e) =>
      p['editedAt'] == e.stamp.editedAtMs &&
      p['device'] == e.stamp.deviceId &&
      p['operation'] == e.stamp.operationId;

  Map<String, Object?>? _pauseFor(WorkspaceEdit e) {
    final p = edits.database.read('syncState', _pauseId(e));
    return p != null && _same(p, e) ? p : null;
  }

  @override
  List<WorkspaceEdit> eligiblePending() => edits.inTransaction(
    (j) => j.pending.where((e) => _pauseFor(e) == null).toList(),
  );

  /// Parks exactly this pending operation. No-op if it is no longer the
  /// pending operation for its field (a newer edit or an ack got there first).
  @override
  void pause(
    WorkspaceEdit edit,
    WorkspacePauseCause cause,
    WorkspaceRevisions at,
  ) {
    if (!at.valid) throw const FormatException('Invalid revisions');
    edits.inTransaction((journal) {
      final current = journal.pending.where(
        (p) =>
            p.entryId == edit.entryId &&
            p.incarnation == edit.incarnation &&
            p.field == edit.field &&
            p.stamp.compareTo(edit.stamp) == 0,
      );
      if (current.isEmpty) return;
      edits.database.put('syncState', _pauseId(edit), {
        'editedAt': edit.stamp.editedAtMs,
        'device': edit.stamp.deviceId,
        'operation': edit.stamp.operationId,
        'cause': cause.name,
        'rev': at.toJson(),
      });
    });
  }

  /// The operations currently parked, with their cause. For diagnostics and UI
  /// that wants to say sync is waiting; never a prompt requirement.
  Map<WorkspaceEdit, WorkspacePauseCause> paused() =>
      edits.inTransaction((journal) {
        final out = <WorkspaceEdit, WorkspacePauseCause>{};
        for (final e in journal.pending) {
          final p = _pauseFor(e);
          if (p != null) out[e] = _cause(p);
        }
        return out;
      });

  static WorkspacePauseCause _cause(Map<String, Object?> p) {
    final c = WorkspacePauseCause.values.where((v) => v.name == p['cause']);
    if (c.isEmpty) throw const FormatException('Invalid pause cause');
    return c.single;
  }

  /// Re-arms parked operations whose watched revision has changed since the
  /// pause. Also drops stale records for operations that are no longer pending.
  /// Never touches the pending edits. Returns how many were re-armed.
  int rearm(WorkspaceRevisions now) => edits.inTransaction((journal) {
    final pending = {for (final e in journal.pending) _pauseId(e): e};
    var count = 0;
    final rows = edits.database.records('syncState');
    for (final row in rows.entries) {
      if (!row.key.startsWith('pause:')) continue;
      final e = pending[row.key];
      if (e == null || !_same(row.value, e)) {
        edits.database.remove('syncState', row.key);
        continue;
      }
      final rev = row.value['rev'];
      if (rev is! Map) throw const FormatException('Invalid pause revisions');
      final nowJson = now.toJson();
      final changed = watchedRevisions[_cause(row.value)]!.any(
        (k) => rev[k] != nowJson[k],
      );
      if (changed) {
        edits.database.remove('syncState', row.key);
        count++;
      }
    }
    return count;
  });

  @override
  String toString() => 'DurableWorkspaceSyncStore(redacted)';
}
