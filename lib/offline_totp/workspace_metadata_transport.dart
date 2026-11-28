import 'dart:convert';

import 'workspace_edit_journal.dart';
import 'workspace_sync_pause.dart';

export 'workspace_sync_pause.dart'
    show
        WorkspacePauseCause,
        WorkspaceTransportException,
        WorkspaceTransportFailure;
import 'workspace_sync_pump.dart';

/// Who owns a metadata field. Owner fields (label, account) are shared with
/// everyone who can see the entry and need manage authority. Viewer fields
/// (pinned, tag/*) are private to the signed-in viewer. This is decided from
/// the field name only, never inferred from the owner string.
enum WorkspaceFieldNamespace { ownerShared, viewerPrivate }

WorkspaceFieldNamespace workspaceFieldNamespace(String field) {
  if (field == 'label' || field == 'account') {
    return WorkspaceFieldNamespace.ownerShared;
  }
  if (field == 'pinned' || field.startsWith('tag/')) {
    return WorkspaceFieldNamespace.viewerPrivate;
  }
  throw FormatException('Unsupported metadata field');
}

/// A raw reply from the injected authenticated request. The caller supplies
/// bearer, base URL, no-redirect and no-cookie policy. This adapter never sees
/// a credential.
final class WorkspaceMetadataReply {
  const WorkspaceMetadataReply(this.status, this.body);
  final int status;
  final String body;
}

/// Maps a non-200 reply to a pause cause using the server's error contract.
/// Return null to fall back to the conservative default. The adapter makes no
/// status-based authority claim of its own.
typedef WorkspaceRejectionClassifier = WorkspacePauseCause? Function(
  int status,
  String body,
);

/// The proposed server error envelope, exactly {"error": code}. A code is only
/// honored with its proposed status; any other pairing, unknown code, extra key
/// or malformed body returns null and the conservative default applies.
///   401 session_required      -> session
///   403 scope_revoked         -> authority
///   404 incarnation_changed   -> authority
///   422 tag_missing       -> tagMissing (status pairing to be confirmed)
///   400 invalid_edit          -> schema
///   409 inconsistent_operation-> schema
/// Transient statuses (408/425/429/5xx) are never mapped here: they back off.
WorkspacePauseCause? contractRejectionClassifier(int status, String body) {
  if (body.length > 256) return null;
  final Object? json;
  try {
    json = jsonDecode(body);
  } catch (_) {
    return null;
  }
  if (json is! Map<String, Object?> ||
      json.length != 1 ||
      json['error'] is! String) {
    return null;
  }
  return switch ((status, json['error'])) {
    (401, 'session_required') => WorkspacePauseCause.session,
    (403, 'scope_revoked') => WorkspacePauseCause.authority,
    (404, 'incarnation_changed') => WorkspacePauseCause.authority,
    (422, 'tag_missing') => WorkspacePauseCause.tagMissing,
    (400, 'invalid_edit') => WorkspacePauseCause.schema,
    (409, 'inconsistent_operation') => WorkspacePauseCause.schema,
    _ => null,
  };
}

typedef WorkspaceMetadataRequest = Future<WorkspaceMetadataReply> Function(
  String path,
  Map<String, Object?> body,
);

/// Strict native transport for POST /v1/manage/workspace/metadata. One edit per
/// request. It sends the edit exactly as stored, so the original edit time,
/// device and operation id survive every retry. The edit owner is the
/// authenticated viewer's workspace identity; the incarnation is the
/// server-issued opaque revision, passed through unchanged. It returns the server's winners
/// only after validating them; the pump still requires a winner for the same
/// field that is not older than the submitted edit before it acknowledges.
/// Unmounted until the server contract is confirmed.
final class WorkspaceMetadataTransport implements WorkspaceSyncTransport {
  WorkspaceMetadataTransport({
    required this.request,
    required this.expectedScope,
    required this.canEditOwnerFields,
    this.classify,
  });
  final WorkspaceRejectionClassifier? classify;
  static const path = '/v1/manage/workspace/metadata';
  static const maxRequestBytes = 2048;
  static const maxReplyBytes = 16384;
  static const maxWinners = 1;
  final WorkspaceMetadataRequest request;

  /// The authenticated owner/install/epoch scope the caller is draining for.
  final String Function() expectedScope;

  /// True only when the viewer may edit the shared label/account of this entry.
  final bool Function(String entryId) canEditOwnerFields;

  @override
  Future<List<WorkspaceEdit>> submit(String scope, WorkspaceEdit edit) async {
    const refuse = WorkspaceTransportException(
      WorkspaceTransportFailure.refusedLocally,
    );
    if (scope != expectedScope()) throw refuse;
    final ns = switch (edit.field) {
      'deleted' => throw refuse,
      final f => workspaceFieldNamespace(f),
    };
    if (ns == WorkspaceFieldNamespace.ownerShared &&
        !canEditOwnerFields(edit.entryId)) {
      throw refuse;
    }
    final body = <String, Object?>{
      'edits': [edit.toJson()],
    };
    if (utf8.encode(jsonEncode(body)).length > maxRequestBytes) throw refuse;

    final WorkspaceMetadataReply reply;
    try {
      reply = await request(path, body);
    } on WorkspaceTransportException {
      rethrow;
    } catch (_) {
      throw const WorkspaceTransportException(
        WorkspaceTransportFailure.retryable,
      );
    }
    final s = reply.status;
    if (s != 200) {
      // Transient transport conditions back off and retry. Everything else is
      // parked per operation: the server's contract decides the cause, and an
      // unmapped reply is `unclassified`, never assumed to be an auth failure.
      final transient = s == 408 || s == 425 || s == 429 || s >= 500;
      final mapped = classify?.call(s, reply.body);
      if (mapped == null && transient) {
        throw WorkspaceTransportException(
          WorkspaceTransportFailure.retryable,
          s,
        );
      }
      throw WorkspaceTransportException(
        WorkspaceTransportFailure.rejected,
        s,
        mapped ?? WorkspacePauseCause.unclassified,
      );
    }
    return _parse(reply.body, edit);
  }

  List<WorkspaceEdit> _parse(String text, WorkspaceEdit sent) {
    const bad = WorkspaceTransportException(
      WorkspaceTransportFailure.malformedReply,
      null,
      WorkspacePauseCause.schema,
    );
    try {
      if (utf8.encode(text).length > maxReplyBytes) throw bad;
      final json = jsonDecode(text);
      if (json is! Map<String, Object?> ||
          json.length != 1 ||
          json['winners'] is! List) {
        throw bad;
      }
      final raw = json['winners'] as List;
      if (raw.length != maxWinners) throw bad;
      final winners = <WorkspaceEdit>[];
      final keys = <String>{};
      for (final item in raw) {
        if (item is! Map<String, Object?>) throw bad;
        final w = WorkspaceEdit.fromJson(item); // exactly the 8 known keys
        if (w.ownerId != sent.ownerId ||
            w.field == 'deleted' ||
            !keys.add('${w.entryId}/${w.incarnation}/${w.field}')) {
          throw bad;
        }
        winners.add(w);
      }
      // The reply is about the edit we sent: it must contain a winner for that
      // exact entry, incarnation and field, and nothing else may be unrelated.
      final own = winners.where(
        (w) =>
            w.entryId == sent.entryId &&
            w.incarnation == sent.incarnation &&
            w.field == sent.field,
      );
      // The winner may be a newer operation from another device, but never
      // older than what we sent: that would be an unconfirmed write.
      if (own.length != 1 ||
          own.single.stamp.compareTo(sent.stamp) < 0 ||
          winners.any(
            (w) =>
                w.entryId != sent.entryId || w.incarnation != sent.incarnation,
          )) {
        throw bad;
      }
      return List.unmodifiable(winners);
    } on WorkspaceTransportException {
      rethrow;
    } catch (_) {
      throw bad;
    }
  }

  @override
  String toString() => 'WorkspaceMetadataTransport(redacted)';
}
