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
    this.restoreRequested = false,
    this.refusals = 0,
  });

  final String entryId;
  final String incarnation;
  final EditStamp stamp;

  /// How many times in a row the server refused this intent. One refusal can be
  /// an edge block or a truncated body, so only a run of them drops the record
  /// (app#722 review); any reply that is not a refusal breaks the run.
  final int refusals;

  /// The owner asked for this entry back while its deletion was still queued.
  /// The record stays until the drain has resolved it, so a crash cannot strand
  /// the request: a delete that was never sent is dropped, and one that was sent
  /// is undone on the server (app#718 review).
  final bool restoreRequested;

  PendingEntryDelete withRestoreRequested(bool value) => PendingEntryDelete(
    entryId: entryId,
    incarnation: incarnation,
    stamp: stamp,
    restoreRequested: value,
    refusals: refusals,
  );

  PendingEntryDelete withRefusals(int value) => PendingEntryDelete(
    entryId: entryId,
    incarnation: incarnation,
    stamp: stamp,
    restoreRequested: restoreRequested,
    refusals: value,
  );

  Map<String, Object?> toJson() => {
    'entryId': entryId,
    'incarnation': incarnation,
    'editedAtMs': stamp.editedAtMs,
    'deviceId': stamp.deviceId,
    'operationId': stamp.operationId,
    'restoreRequested': restoreRequested,
    'refusals': refusals,
  };

  static PendingEntryDelete fromJson(Map<String, Object?> json) {
    // Five fields is a record written before the restore flag existed, six
    // before the refusal count. Anything else is a record this build does not
    // understand.
    if ((json.length != 5 && json.length != 6 && json.length != 7) ||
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
    final restoreRequested = json['restoreRequested'] ?? false;
    if (restoreRequested is! bool) {
      throw const FormatException('Invalid entry delete record');
    }
    final refusals = json['refusals'] ?? 0;
    if (refusals is! int || refusals < 0) {
      throw const FormatException('Invalid entry delete record');
    }
    return PendingEntryDelete(
      entryId: entryId,
      incarnation: incarnation,
      stamp: EditStamp(editedAtMs, deviceId, operationId),
      restoreRequested: restoreRequested,
      refusals: refusals,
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
    final existing = database.read(kind, entryId);
    if (existing != null) {
      // Deleting again while a restore was pending is the owner changing their
      // mind back: the delete stands, and the drain must send it rather than
      // undo it.
      final record = PendingEntryDelete.fromJson(existing);
      if (!record.restoreRequested) return false;
      database.put(kind, entryId, record.withRestoreRequested(false).toJson());
      return true;
    }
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

  /// Marks a queued deletion as one the owner wants back. The record is kept on
  /// purpose: it is the only durable proof that a delete might already have left
  /// the device, and the drain resolves it (drop it if it never went, undo it on
  /// the server if it did). Returns false when there is no queued delete.
  bool setRestoreRequested(String entryId) => database.transaction(() {
    final stored = database.read(kind, entryId);
    if (stored == null) return false;
    final record = PendingEntryDelete.fromJson(stored);
    if (record.restoreRequested) return true;
    database.put(kind, entryId, record.withRestoreRequested(true).toJson());
    return true;
  });

  /// Counts one more refusal in a row for this record and returns the run so far.
  /// The count lives on the record, so a restart cannot turn a run into a single
  /// reply and drop an intent the server might still accept.
  int countRefusal(String entryId) => database.transaction(() {
    final stored = database.read(kind, entryId);
    if (stored == null) return 0;
    final record = PendingEntryDelete.fromJson(stored);
    final next = record.withRefusals(record.refusals + 1);
    database.put(kind, entryId, next.toJson());
    return next.refusals;
  });

  /// Breaks the refusal run: this reply was not a refusal, it was a transient
  /// answer that asked for a later retry. A no-op when the run is already zero.
  bool resetRefusals(String entryId) => database.transaction(() {
    final stored = database.read(kind, entryId);
    if (stored == null) return false;
    final record = PendingEntryDelete.fromJson(stored);
    if (record.refusals == 0) return false;
    database.put(kind, entryId, record.withRefusals(0).toJson());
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
