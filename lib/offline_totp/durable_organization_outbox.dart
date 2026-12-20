import 'dart:convert';

import 'encrypted_workspace_database.dart';
import 'offline_organization_intents.dart';
import 'workspace_edit_journal.dart';

/// Persists personal organization intent and the optimistic UI projection in
/// the already-admitted encrypted owner/install/epoch database. No server
/// mutation, key access, shared-entry grant or remote acknowledgement here.
final class DurableOrganizationOutbox {
  const DurableOrganizationOutbox(this.database);
  final EncryptedWorkspaceDatabase database;

  static const _baseline = 'organization';
  static const _optimistic = 'organization-optimistic';

  Map<String, Object?>? _record() =>
      database.read('syncState', _optimistic) ??
      database.read('syncState', _baseline);
  Map<String, Object?>? _document(Map<String, Object?>? record) =>
      record == null
      ? null
      : {'tags': record['tags'], 'entries': record['entries']};

  /// The revision the projection's optimistic edits are staged against: the
  /// authoritative server revision, or 0 before the first sync.
  int projectionRevision() => _record()?['revision'] as int? ?? 0;

  Map<String, Object?> projection(Set<String> owned) =>
      OfflineOrganizationDraft.project(
        before: _document(_record()),
        owned: owned,
      );

  /// Remains true after an exact acknowledgement until an authenticated
  /// refresh replaces the optimistic after-image with its new baseline.
  bool get hasOptimisticProjection =>
      database.read('syncState', _optimistic) != null;

  List<OfflineOrganizationIntent> pending() {
    final out = <OfflineOrganizationIntent>[];
    String? after;
    while (true) {
      final page = database.organizationIntentPage(after: after);
      if (page.isEmpty) break;
      for (final MapEntry(key: id, value: json) in page.entries) {
        final intent = OfflineOrganizationIntent.fromJson(json);
        if (intent.stamp.operationId != id ||
            intent.stamp.deviceId != database.install) {
          throw const FormatException(
            'Stored organization intent scope mismatch',
          );
        }
        out.add(intent);
      }
      after = page.keys.last;
      if (page.length < 512) break;
    }
    out.sort((a, b) => a.stamp.compareTo(b.stamp));
    return List.unmodifiable(out);
  }

  List<OfflineOrganizationIntent> applyDraft({
    required Map<String, Object?> expected,
    required Map<String, Object?> draft,
    required Set<String> owned,
    required Map<String, String> incarnations,
    required Map<String, String> draftIncarnations,
    required EditStamp Function() stamp,
    void Function()? beforeCommit,
    Map<String, int> createdAt = const {},
  }) => database.transaction(() {
    final original = _record();
    final current = OfflineOrganizationDraft.project(
      before: _document(original),
      owned: owned,
    );
    final seen = OfflineOrganizationDraft.project(
      after: expected,
      owned: owned,
    );
    if (jsonEncode(current) != jsonEncode(seen)) {
      throw StateError('Organization changed before this edit was saved');
    }
    final intents = OfflineOrganizationDraft.plan(
      before: current,
      after: draft,
      owned: owned,
      incarnations: incarnations,
      stamp: stamp,
      createdAt: createdAt,
    );
    if (intents.isEmpty) return const [];
    if (intents.any(
      (intent) =>
          intent.entry != null &&
          draftIncarnations[intent.entry] != incarnations[intent.entry],
    )) {
      throw StateError('An entry changed before this edit was saved');
    }
    final retired = {
      for (final entry in pending())
        if (entry.action == OfflineOrganizationAction.deleteTag) entry.tag,
    };
    for (final intent in intents) {
      final id = intent.stamp.operationId;
      if (intent.stamp.deviceId != database.install ||
          database.read('organizationIntent', id) != null ||
          (intent.action == OfflineOrganizationAction.createTag &&
              retired.contains(intent.tag))) {
        throw const FormatException('Conflicting organization intent');
      }
      database.put('organizationIntent', id, intent.toJson());
    }
    database.put('syncState', _optimistic, {
      'revision': original?['revision'] ?? 0,
      ...OfflineOrganizationDraft.project(
        before: current,
        after: draft,
        owned: owned,
      ),
    });
    beforeCommit?.call();
    return intents;
  });

  /// Confirmed tag definitions from the last baseline refresh: id to label.
  /// Pending creates/renames are not included; this is the server's view.
  Map<String, String> confirmedTags() {
    final record = database.read('syncState', _baseline);
    final tags = record?['tags'];
    if (tags is! List) return const {};
    return {
      for (final t in tags)
        if (t is Map && t['id'] is String && t['label'] is String)
          t['id'] as String: t['label'] as String,
    };
  }

  /// The server confirmed or reconciled this exact operation. Only the
  /// intent record is removed; the optimistic projection is untouched, so a
  /// confirmed change never visually reverts before the next confirmed
  /// refresh recomputes the projection.
  void acknowledge(String operationId) => database.transaction(
    () => database.remove('organizationIntent', operationId),
  );

  /// The OFF discard choice: drop every queued intent and reset the visible
  /// projection to the last server-confirmed baseline. Caller holds the
  /// transaction, so the discard commits with the rest of the queue choice.
  void dropAllInTransaction({
    required Set<String> owned,
    required Map<String, String> incarnations,
    Map<String, String> verifiedUnboundBindings = const {},
  }) {
    for (final intent in pending()) {
      database.remove('organizationIntent', intent.stamp.operationId);
    }
    _recompute(owned, incarnations, verifiedUnboundBindings);
  }

  /// A verified permanent rejection: drop the intent and recompute the local
  /// projection without it, in one transaction. This is the visible rollback
  /// of an edit the server proved irreconcilable; the caller warns the user.
  void dropRejected(
    String operationId, {
    required Set<String> owned,
    required Map<String, String> incarnations,
    Map<String, String> verifiedUnboundBindings = const {},
  }) => database.transaction(() {
    database.remove('organizationIntent', operationId);
    _recompute(owned, incarnations, verifiedUnboundBindings);
  });

  void _recompute(
    Set<String> owned,
    Map<String, String> incarnations,
    Map<String, String> verifiedUnboundBindings,
  ) {
    final baseline = database.read('syncState', _baseline);
    if (baseline == null) {
      database.remove('syncState', _optimistic);
      return;
    }
    final confirmed = OfflineOrganizationDraft.project(
      after: _document(baseline) ?? OfflineOrganizationDraft.empty,
      owned: owned,
    );
    final waiting = pending();
    final optimistic = waiting.isEmpty
        ? null
        : OfflineOrganizationDraft.overlay(
            baseline: confirmed,
            pending: waiting,
            owned: owned,
            incarnations: incarnations,
            verifiedUnboundBindings: verifiedUnboundBindings,
          );
    if (optimistic == null) {
      database.remove('syncState', _optimistic);
    } else {
      database.put('syncState', _optimistic, {
        'revision': baseline['revision'] ?? 0,
        ...optimistic,
      });
    }
  }

  /// Rebinds queued intents from local-only entry IDs to the server entry IDs
  /// the authenticated pending-add upload returned for them (the upload
  /// acknowledgement under the batch nonce is the lineage proof, not a
  /// matching ID). A rebound intent keeps a null incarnation: the current
  /// binding still comes from an authenticated refresh. Nothing is
  /// acknowledged or dropped here. Must run inside the caller's
  /// database.transaction, so a rejected rebinding rolls back with the
  /// caller's own bookkeeping and leaves every queued intent untouched.
  void rebindEntries(
    Map<String, String> localToActual, {
    ({String admission, String nonce})? uploadReceipt,
  }) {
    if (localToActual.isEmpty) return;
    final targets = localToActual.values.toSet();
    if (targets.length != localToActual.length ||
        localToActual.keys.any(targets.contains)) {
      throw ArgumentError('Conflicting entry rebinding');
    }
    for (final intent in pending()) {
      final actual = localToActual[intent.entry];
      if (actual == null) continue;
      if (intent.incarnation != null ||
          intent.uploadReceipt != null ||
          intent.targetCreatedAt != null) {
        throw const FormatException('Cannot rebind a proof-carrying intent');
      }
      database.put(
        'organizationIntent',
        intent.stamp.operationId,
        OfflineOrganizationIntent(
          action: intent.action,
          stamp: intent.stamp,
          entry: actual,
          uploadReceipt: uploadReceipt,
          tag: intent.tag,
          value: intent.value,
        ).toJson(),
      );
    }
  }

  /// Completes an unbound operation only when its upload receipt or original
  /// server creation identity agrees with the current complete bootstrap.
  /// A matching entry ID alone never supplies proof.
  void bindVerifiedIntents(
    Map<String, String> verifiedOwnedBindings,
    Map<String, int> verifiedCreatedAt,
  ) {
    final waiting = pending()
        .where(
          (intent) =>
              intent.incarnation == null &&
              verifiedOwnedBindings.containsKey(intent.entry) &&
              (intent.uploadReceipt != null ||
                  (intent.targetCreatedAt != null &&
                      intent.targetCreatedAt ==
                          verifiedCreatedAt[intent.entry])),
        )
        .toList();
    if (waiting.isEmpty) return;
    database.transaction(() {
      for (final intent in waiting) {
        database.put(
          'organizationIntent',
          intent.stamp.operationId,
          OfflineOrganizationIntent(
            action: intent.action,
            stamp: intent.stamp,
            entry: intent.entry,
            incarnation: verifiedOwnedBindings[intent.entry],
            uploadReceipt: intent.uploadReceipt,
            targetCreatedAt: intent.targetCreatedAt,
            tag: intent.tag,
            value: intent.value,
          ).toJson(),
        );
      }
    });
  }

  /// Confirmed refresh and still-pending local projection move together. A
  /// refresh is not an acknowledgement, even if it happens to match a draft.
  /// Supply [reconciledOperationId] only after the authoritative replay reply
  /// independently establishes the outcome of that exact operation.
  bool refreshBaseline({
    required int revision,
    required Map<String, Object?> document,
    required Set<String> owned,
    required Map<String, String> incarnations,
    Map<String, String> verifiedUnboundBindings = const {},
    String? reconciledOperationId,
  }) => database.transaction(() {
    if (revision < 0) {
      throw const FormatException('Invalid organization revision');
    }
    final priorRevision = database.read('syncState', _baseline)?['revision'];
    if (priorRevision is int && revision < priorRevision) return false;
    final confirmed = OfflineOrganizationDraft.project(
      after: document,
      owned: owned,
    );
    final queued = pending();
    if (reconciledOperationId != null &&
        !queued.any((i) => i.stamp.operationId == reconciledOperationId)) {
      return false;
    }
    final waiting = [
      for (final intent in queued)
        if (intent.stamp.operationId != reconciledOperationId) intent,
    ];
    // A recovery receipt is about an exact queued operation, not a reusable
    // permission for any historical draft with the same entry ID.
    final byOperation = {
      for (final intent in waiting) intent.stamp.operationId: intent,
    };
    if (verifiedUnboundBindings.entries.any((e) {
      final intent = byOperation[e.key];
      final id = intent?.entry;
      return intent == null ||
          intent.incarnation != null ||
          !owned.contains(id) ||
          incarnations[id] != e.value;
    })) {
      throw const FormatException(
        'Unbound lineage does not match refreshed admission',
      );
    }
    final optimistic = waiting.isEmpty
        ? null
        : OfflineOrganizationDraft.overlay(
            baseline: confirmed,
            pending: waiting,
            owned: owned,
            incarnations: incarnations,
            verifiedUnboundBindings: verifiedUnboundBindings,
          );
    if (reconciledOperationId != null) {
      database.remove('organizationIntent', reconciledOperationId);
    }
    database.put('syncState', _baseline, {'revision': revision, ...confirmed});
    if (optimistic == null) {
      database.remove('syncState', _optimistic);
    } else {
      database.put('syncState', _optimistic, {
        'revision': revision,
        ...optimistic,
      });
    }
    return true;
  });
}
