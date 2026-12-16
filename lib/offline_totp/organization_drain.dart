import 'dart:convert';

import 'durable_organization_outbox.dart';
import 'offline_organization_intents.dart';
import 'workspace_edit_journal.dart';
import 'workspace_metadata_transport.dart';

/// What happened to one queued intent during a drain pass.
enum OrganizationDrainDisposition {
  /// The server confirmed this exact operation.
  acknowledged,

  /// The server's actual newer state won (last-writer-wins, or a delete beat
  /// a create/rename). Ordinary reconciliation: no warning.
  reconciled,

  /// A verified permanent rejection (entry or tag gone, conflicting operation,
  /// label clash). The local edit rolls back and the user gets a warning.
  rejected,

  /// Kept pending: binding unknown, projection-dependent refusal (size or
  /// entry cap, organization changed, clock skew), or lost session. Never an
  /// acknowledgement; a later drain with fresher state retries.
  deferred,
}

final class OrganizationDrainReport {
  int acknowledged = 0, reconciled = 0, deferred = 0;

  /// Rejected operations with the server's typed cause, for the rollback
  /// warning. Deliberately without entry/tag/label details in toString.
  final List<({String operationId, String cause})> rejected = [];

  /// The pass stopped early (connectivity, session, or a deferral that later
  /// operations depend on). Remaining intents stay queued in order.
  bool stopped = false;

  @override
  String toString() =>
      'OrganizationDrainReport(acknowledged: $acknowledged, reconciled: $reconciled, rejected: ${rejected.length}, deferred: $deferred, stopped: $stopped)';
}

/// Replays queued offline organization intents to the authenticated metadata
/// endpoint in stamp order, after pending key uploads have rebound their
/// entry IDs. No intent is ever acknowledged or discarded on a transport
/// failure or a projection-dependent refusal. A tag definition travels as a
/// `tagEdits` sibling with its original stamp; pins and memberships travel as
/// ordinary `edits` with the intent's original verified incarnation. An
/// intent without that binding stays queued. The caller supplies the live
/// authenticated owner and scope.
final class OrganizationDrain {
  OrganizationDrain({
    required this.outbox,
    required this.request,
    required this.scope,
    required this.owner,
    required this.owned,
    required this.incarnations,
    this.refresh,
    this.reconcile,
    this.isCurrent,
  });
  final DurableOrganizationOutbox outbox;
  final WorkspaceMetadataRequest request;

  /// The authenticated owner/install/epoch scope, as the metadata transport
  /// expects it, and the signed-in owner. Live callbacks: a drained queue
  /// must never outlive the session it belongs to.
  final String Function() scope;
  final String Function() owner;

  /// Owned entry IDs from the last authenticated refresh, for rollback
  /// reprojection of verified rejections.
  final Set<String> Function() owned;

  /// Entry ID to current server incarnation from the last authenticated
  /// refresh.
  final Map<String, String> Function() incarnations;

  /// One fresh authenticated refresh (bootstrap + baseline), returning true
  /// only when it completed. Called at most once per pass, and only when a
  /// tag discard decision needs a current baseline. Without it, or when it
  /// fails, nothing is discarded on possibly stale state.
  final Future<bool> Function()? refresh;

  /// Atomically installs the authoritative document and removes the exact
  /// operation this pass has just proved lost or already satisfied.
  final Future<bool> Function(String operationId)? reconcile;
  final bool Function()? isCurrent;
  bool _refreshed = false;
  Future<bool> _refreshOnce() async {
    if (_refreshed) return false;
    _refreshed = true;
    try {
      return await refresh?.call() ?? false;
    } catch (_) {
      return false;
    }
  }

  static const _path = '/v1/manage/workspace/metadata';

  Future<OrganizationDrainReport> drain({int maxOperations = 200}) async {
    final report = OrganizationDrainReport();
    final admittedScope = scope(), admittedOwner = owner();
    bool current() =>
        (isCurrent?.call() ?? true) &&
        scope() == admittedScope &&
        owner() == admittedOwner;
    var sent = 0;
    final waitingEntries = <String>{};
    for (final intent in _replayOrder(outbox.pending())) {
      if (!current() || sent >= maxOperations || report.stopped) break;
      final target = intent.entry;
      if (target != null &&
          (intent.incarnation == null || waitingEntries.contains(target))) {
        // A legacy intent without lineage must never send, disappear, or
        // hold unrelated entries and independent tag definitions indefinitely.
        // Keep edits to that same entry ordered until lineage is available.
        waitingEntries.add(target);
        report.deferred++;
        continue;
      }
      var outcome = await _replay(intent);
      if (!current()) break;
      if (outcome.$1 == OrganizationDrainDisposition.reconciled) {
        var applied = false;
        try {
          applied = await reconcile?.call(intent.stamp.operationId) ?? false;
        } catch (_) {
          // Keep the optimistic edit when its authoritative replacement failed.
        }
        if (!current()) break;
        if (!applied) outcome = (OrganizationDrainDisposition.deferred, null);
      }
      sent++;
      switch (outcome.$1) {
        case OrganizationDrainDisposition.acknowledged:
          report.acknowledged++;
          outbox.acknowledge(intent.stamp.operationId);
        case OrganizationDrainDisposition.reconciled:
          report.reconciled++;
        case OrganizationDrainDisposition.rejected:
          outbox.dropRejected(
            intent.stamp.operationId,
            owned: owned(),
            incarnations: incarnations(),
          );
          report.rejected.add((
            operationId: intent.stamp.operationId,
            cause: outcome.$2!,
          ));
        case OrganizationDrainDisposition.deferred:
          report.deferred++;
          // Later operations may depend on this one (a membership after its
          // tag create), so the pass stops in order.
          report.stopped = true;
      }
    }
    return report;
  }

  /// Within one draft, create and membership can share a millisecond; a
  /// random operation ID is not evidence that the membership came first.
  Iterable<OfflineOrganizationIntent> _replayOrder(
    List<OfflineOrganizationIntent> pending,
  ) sync* {
    final creates = <String, OfflineOrganizationIntent>{};
    for (final intent in pending) {
      if (intent.action == OfflineOrganizationAction.createTag) {
        creates.putIfAbsent(intent.tag!, () => intent);
      }
    }
    final emitted = <String>{};
    for (final intent in pending) {
      if (intent.action == OfflineOrganizationAction.membership ||
          intent.action == OfflineOrganizationAction.renameTag) {
        final create = creates[intent.tag];
        if (create != null && emitted.add(create.stamp.operationId)) {
          yield create;
        }
      }
      if (emitted.add(intent.stamp.operationId)) yield intent;
    }
  }

  Future<(OrganizationDrainDisposition, String?)> _replay(
    OfflineOrganizationIntent intent,
  ) async {
    final isDefinition =
        intent.action != OfflineOrganizationAction.pin &&
        intent.action != OfflineOrganizationAction.membership;
    if (isDefinition) return _replayDefinition(intent);
    // An intent with a known binding is replayed with THAT incarnation,
    // never a substituted current one: the server's typed reply is the proof
    // of whether the entry is still the same lifecycle.
    final bound = intent.incarnation;
    if (bound == null) {
      // An incarnation read by ID is not evidence about the original local
      // intent. Without a verified binding for that operation, preserve it.
      return (OrganizationDrainDisposition.deferred, null);
    }
    final edit = WorkspaceEdit(
      ownerId: owner(),
      entryId: intent.entry!,
      incarnation: bound,
      field: intent.action == OfflineOrganizationAction.pin
          ? 'pinned'
          : 'tag/${intent.tag!}',
      value: intent.value!,
      stamp: intent.stamp,
    );
    final body = <String, Object?>{
      'edits': [edit.toJson()],
    };
    final WorkspaceMetadataReply reply;
    try {
      reply = await request(_path, body);
    } catch (_) {
      return (OrganizationDrainDisposition.deferred, null);
    }
    if (reply.status == 200) return _winner(reply.body, edit);
    return _classified(reply, intent);
  }

  Future<(OrganizationDrainDisposition, String?)> _replayDefinition(
    OfflineOrganizationIntent intent,
  ) async {
    final body = <String, Object?>{
      'tagEdits': [
        {
          'owner': owner(),
          'tag': intent.tag!,
          'action': intent.action.name,
          'value': intent.value,
          'editedAt': intent.stamp.editedAtMs,
          'device': intent.stamp.deviceId,
          'operation': intent.stamp.operationId,
        },
      ],
    };
    final WorkspaceMetadataReply reply;
    try {
      reply = await request(_path, body);
    } catch (_) {
      return (OrganizationDrainDisposition.deferred, null);
    }
    if (reply.status == 200) return _tagWinner(reply.body, intent);
    return _classified(reply, intent);
  }

  (OrganizationDrainDisposition, String?) _winner(
    String body,
    WorkspaceEdit edit,
  ) {
    final winners = _parseWinners(body, 'winners');
    if (winners == null) return (OrganizationDrainDisposition.deferred, null);
    final winner = winners.single;
    if (winner['owner'] != edit.ownerId ||
        winner['entry'] != edit.entryId ||
        winner['incarnation'] != edit.incarnation ||
        winner['field'] != edit.field ||
        winner['value'] is! bool) {
      return (OrganizationDrainDisposition.deferred, null);
    }
    final stamp = _winnerStamp(winner);
    if (stamp == null) return (OrganizationDrainDisposition.deferred, null);
    final order = stamp.compareTo(edit.stamp);
    if (order == 0 && winner['value'] == edit.value) {
      return (OrganizationDrainDisposition.acknowledged, null);
    }
    // A newer operation from anywhere already holds the field.
    if (order > 0) return (OrganizationDrainDisposition.reconciled, null);
    // A winner older than what we sent is not a confirmation of anything.
    return (OrganizationDrainDisposition.deferred, null);
  }

  (OrganizationDrainDisposition, String?) _tagWinner(
    String body,
    OfflineOrganizationIntent intent,
  ) {
    final winners = _parseWinners(body, 'tagWinners');
    if (winners == null) return (OrganizationDrainDisposition.deferred, null);
    final own = winners.where(
      (w) => w['owner'] == owner() && w['tag'] == intent.tag,
    );
    if (own.length != 1) return (OrganizationDrainDisposition.deferred, null);
    final winner = own.single;
    final stamp = _winnerStamp(winner);
    final deleted = winner['deleted'];
    final value = winner['value'];
    if (stamp == null ||
        deleted is! bool ||
        (deleted ? value != null : value is! String)) {
      return (OrganizationDrainDisposition.deferred, null);
    }
    final order = stamp.compareTo(intent.stamp);
    if (order == 0) {
      final expectedDeleted =
          intent.action == OfflineOrganizationAction.deleteTag;
      return deleted == expectedDeleted && value == intent.value
          ? (OrganizationDrainDisposition.acknowledged, null)
          : (OrganizationDrainDisposition.deferred, null);
    }
    // Delete always wins. Live winners use the same complete stamp ordering
    // as workspace metadata and the server tag definition endpoint.
    if (deleted || order > 0) {
      return (OrganizationDrainDisposition.reconciled, null);
    }
    return (OrganizationDrainDisposition.deferred, null);
  }

  EditStamp? _winnerStamp(Map<String, Object?> winner) {
    final at = winner['editedAt'],
        device = winner['device'],
        operation = winner['operation'];
    if (at is! int || device is! String || operation is! String) return null;
    try {
      return EditStamp(at, device, operation);
    } on FormatException {
      return null;
    }
  }

  List<Map<String, Object?>>? _parseWinners(String body, String key) {
    try {
      if (utf8.encode(body).length > 16384) return null;
      final json = jsonDecode(body);
      if (json is! Map<String, Object?> || json.length != 1) return null;
      final raw = json[key];
      if (raw is! List || raw.length != 1) return null;
      final out = <Map<String, Object?>>[];
      for (final item in raw) {
        if (item is! Map<String, Object?>) return null;
        out.add(item);
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  Future<(OrganizationDrainDisposition, String?)> _classified(
    WorkspaceMetadataReply reply,
    OfflineOrganizationIntent intent,
  ) async {
    final s = reply.status;
    if (s == 408 || s == 425 || s == 429 || s >= 500) {
      return (OrganizationDrainDisposition.deferred, null);
    }
    final error = _errorName(reply.body);
    return switch ((s, error)) {
      // Projection-dependent: the answer can change with fresher state.
      (422, 'organization_too_large') ||
      (422, 'entry_limit') ||
      (409, 'organization_changed') ||
      (400, 'clock_skew') => (OrganizationDrainDisposition.deferred, null),
      // Session and scope are the caller's to restore, never a drop.
      (401, _) || (403, _) => (OrganizationDrainDisposition.deferred, null),
      // A delete whose tag is already gone is satisfied, not rejected.
      (404, 'tag_missing') || (422, 'tag_missing')
          when intent.action == OfflineOrganizationAction.deleteTag =>
        (OrganizationDrainDisposition.reconciled, null),
      // A missing tag or a label clash can still resolve: a pending
      // prerequisite or another device may change the confirmed state. Check
      // one fresh refresh before discarding anything.
      (404, 'tag_missing') ||
      (422, 'tag_missing') ||
      (422, 'tag_label_conflict') => _resolveBeforeDiscard(error!, intent),
      // Verified permanent rejections: roll back locally with a warning.
      (404, 'incarnation_changed') ||
      (409, 'inconsistent_operation') ||
      (
        409,
        'tag_id_conflict',
      ) => (OrganizationDrainDisposition.rejected, error),
      // Anything unmapped is treated as temporary, never as a refusal.
      _ => (OrganizationDrainDisposition.deferred, null),
    };
  }

  Future<(OrganizationDrainDisposition, String?)> _resolveBeforeDiscard(
    String error,
    OfflineOrganizationIntent intent,
  ) async {
    final fresh = await _refreshOnce();
    if (!fresh) return (OrganizationDrainDisposition.deferred, null);
    final tags = outbox.confirmedTags();
    final resolved = switch (error) {
      // The prerequisite tag exists in the confirmed baseline now, or its
      // create is still queued locally and will replay first: retry.
      'tag_missing' =>
        tags.containsKey(intent.tag) ||
            outbox.pending().any(
              (i) =>
                  i.action == OfflineOrganizationAction.createTag &&
                  i.tag == intent.tag,
            ),
      'tag_label_conflict' => _labelMayResolve(intent, tags),
      _ => false,
    };
    return resolved
        ? (OrganizationDrainDisposition.deferred, null)
        : (OrganizationDrainDisposition.rejected, error);
  }

  bool _labelMayResolve(
    OfflineOrganizationIntent intent,
    Map<String, String> tags,
  ) {
    final value = intent.value;
    if (value is! String) return false;
    final label = value.toLowerCase();
    final conflicting = {
      for (final e in tags.entries)
        if (e.key != intent.tag && e.value.toLowerCase() == label) e.key,
    };
    if (conflicting.isEmpty) return true;
    // Another queued operation can still free the requested label. This
    // check never treats an optimistic rename/delete as a confirmed winner.
    final pending = outbox.pending();
    return conflicting.every(
      (tag) => pending.any(
        (i) =>
            i.tag == tag &&
            (i.action == OfflineOrganizationAction.deleteTag ||
                (i.action == OfflineOrganizationAction.renameTag &&
                    i.value is String &&
                    (i.value! as String).toLowerCase() != label)),
      ),
    );
  }

  String? _errorName(String body) {
    try {
      final json = jsonDecode(body);
      if (json is Map<String, Object?> && json['error'] is String) {
        return json['error'] as String;
      }
    } catch (_) {}
    return null;
  }

  @override
  String toString() => 'OrganizationDrain(redacted)';
}
