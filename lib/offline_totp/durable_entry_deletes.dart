import 'encrypted_workspace_database.dart';
import 'workspace_edit_journal.dart';

/// A deletion queued while the server could not be reached.
///
/// The record keeps the exact incarnation it was queued against, so a key that
/// is deleted and later recreated is never confused with the one the owner
/// asked to remove. Deleting is a soft delete: the server keeps the entry in a
/// 48-hour Recently deleted bin, so this record only has to hold the intent
/// until the server confirms it.
final class PendingEntryDelete {
  const PendingEntryDelete({
    required this.entryId,
    required this.incarnation,
    required this.stamp,
  });

  final String entryId;
  final String incarnation;
  final EditStamp stamp;

  Map<String, Object?> toJson() => {
    'entryId': entryId,
    'incarnation': incarnation,
    'editedAtMs': stamp.editedAtMs,
    'deviceId': stamp.deviceId,
    'operationId': stamp.operationId,
  };

  static PendingEntryDelete fromJson(Map<String, Object?> json) {
    if (json.length != 5 ||
        !json.containsKey('entryId') ||
        !json.containsKey('incarnation') ||
        !json.containsKey('editedAtMs') ||
        !json.containsKey('deviceId') ||
        !json.containsKey('operationId')) {
      throw const FormatException('Invalid entry delete record');
    }
    final entryId = json['entryId'];
    final incarnation = json['incarnation'];
    final editedAtMs = json['editedAtMs'];
    final deviceId = json['deviceId'];
    final operationId = json['operationId'];
    if (entryId is! String ||
        entryId.isEmpty ||
        incarnation is! String ||
        incarnation.isEmpty ||
        editedAtMs is! int ||
        deviceId is! String ||
        operationId is! String) {
      throw const FormatException('Invalid entry delete record');
    }
    return PendingEntryDelete(
      entryId: entryId,
      incarnation: incarnation,
      stamp: EditStamp(editedAtMs, deviceId, operationId),
    );
  }
}

/// Deletions queued offline live outside the metadata lane, which refuses the
/// `deleted` field on purpose. This lane keeps them durable across a restart and
/// performs no server work; the drain that replays them is a separate step, so
/// nothing here changes what the user sees.
final class DurableEntryDeletes {
  const DurableEntryDeletes(this.database);

  final EncryptedWorkspaceDatabase database;

  static const kind = 'entryDelete';

  List<PendingEntryDelete> pending() {
    final out = <PendingEntryDelete>[];
    for (final row in database.records(kind).entries) {
      final record = PendingEntryDelete.fromJson(row.value);
      if (row.key != record.entryId) {
        throw const FormatException('Stored entry delete key mismatch');
      }
      out.add(record);
    }
    out.sort((a, b) => a.stamp.compareTo(b.stamp));
    return List.unmodifiable(out);
  }

  PendingEntryDelete? forEntry(String entryId) {
    for (final record in pending()) {
      if (record.entryId == entryId) return record;
    }
    return null;
  }

  /// Queues one deletion. A second queue for the same entry keeps the first
  /// record, so the incarnation it was queued against cannot drift.
  bool queue({
    required String entryId,
    required String incarnation,
    required EditStamp stamp,
  }) => database.transaction(
    () => queueWithin(
      entryId: entryId,
      incarnation: incarnation,
      stamp: stamp,
    ),
  );

  /// Queues inside a transaction the caller already opened, so the record
  /// commits with the local change that hid the entry.
  bool queueWithin({
    required String entryId,
    required String incarnation,
    required EditStamp stamp,
  }) {
    if (entryId.isEmpty || incarnation.isEmpty) return false;
    if (database.read(kind, entryId) != null) return false;
    database.put(
      kind,
      entryId,
      PendingEntryDelete(
        entryId: entryId,
        incarnation: incarnation,
        stamp: stamp,
      ).toJson(),
    );
    return true;
  }

  /// Drops the record and records the restore intent in one transaction, so a
  /// restore that races the drain is never lost halfway: either the delete is
  /// still queued, or the intent is there for the drain to undo the delete on
  /// the server (app#715).
  bool restoreWithin(String entryId, DurableEntryRestoreIntents intents) =>
      database.transaction(() {
        if (database.read(kind, entryId) == null) return false;
        database.remove(kind, entryId);
        intents.addWithin(entryId);
        return true;
      });

  /// Removes the record once the server confirmed the deletion, or when it was
  /// dropped because it could not be applied.
  bool clear(String entryId) => database.transaction(() {
    if (database.read(kind, entryId) == null) return false;
    database.remove(kind, entryId);
    return true;
  });
}

/// A restore the owner asked for while its deletion was still queued.
///
/// It is written in the same transaction that drops the delete record, so the
/// drain can tell two cases apart when it confirms a deletion: nothing was sent
/// (the intent is the only record left, and it is dropped with the delete), or
/// the deletion did reach the server and the intent has to undo it there. The
/// entry is never left missing locally and deleted on the server (app#715).
final class DurableEntryRestoreIntents {
  const DurableEntryRestoreIntents(this.database);

  final EncryptedWorkspaceDatabase database;

  static const kind = 'entryRestore';

  bool has(String entryId) => database.read(kind, entryId) != null;

  Set<String> ids() {
    final out = <String>{};
    for (final row in database.records(kind).entries) {
      out.add(row.key);
    }
    return out;
  }

  /// Records the intent inside a transaction the caller already opened.
  bool addWithin(String entryId) {
    if (entryId.isEmpty) return false;
    if (database.read(kind, entryId) != null) return false;
    database.put(kind, entryId, {'entryId': entryId});
    return true;
  }

  bool clear(String entryId) => database.transaction(() {
    if (database.read(kind, entryId) == null) return false;
    database.remove(kind, entryId);
    return true;
  });
}
