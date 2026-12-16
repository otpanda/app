import 'dart:convert';

import 'workspace_edit_journal.dart';

/// One entry from the authenticated bootstrap that this device may keep
/// offline. Only entries the viewer owns are ever kept: shared (reader) entries
/// and their winners are dropped here so they cannot reach offline storage.
final class BootstrapOwnedEntry {
  const BootstrapOwnedEntry(
    this.entryId,
    this.incarnation,
    this.winners, {
    this.createdAt,
  });
  final int? createdAt;
  final String entryId, incarnation;
  final List<WorkspaceEdit> winners;
}

/// Strict parse of GET /v1/manage/workspace/bootstrap. Any malformed reply is
/// refused as a whole; nothing is partially trusted.
final class WorkspaceBootstrap {
  const WorkspaceBootstrap._(this.revision, this.owned);
  static const path = '/v1/manage/workspace/bootstrap';
  static const maxBytes = 1048576;

  /// Content-derived revision from the server.
  final String revision;
  final List<BootstrapOwnedEntry> owned;

  BootstrapOwnedEntry? ownedEntry(String entryId) {
    for (final e in owned) {
      if (e.entryId == entryId) return e;
    }
    return null;
  }

  static WorkspaceBootstrap parse(String body, {required String viewerId}) {
    const bad = FormatException('Invalid workspace bootstrap');
    if (utf8.encode(body).length > maxBytes) throw bad;
    final Object? json;
    try {
      json = jsonDecode(body);
    } on FormatException {
      throw bad;
    }
    if (json is! Map<String, Object?> ||
        json['revision'] is! String ||
        (json['revision'] as String).isEmpty ||
        json['complete'] != true ||
        json['entries'] is! List) {
      throw bad;
    }
    final owned = <BootstrapOwnedEntry>[];
    final seen = <String>{};
    for (final raw in json['entries'] as List) {
      if (raw is! Map<String, Object?> ||
          raw['entry'] is! String ||
          raw['incarnation'] is! String ||
          raw['role'] is! String ||
          raw['winners'] is! List ||
          !seen.add(raw['entry'] as String)) {
        throw bad;
      }
      if (raw['role'] != 'owner') continue; // shared entries never kept
      final entry = raw['entry'] as String;
      final incarnation = raw['incarnation'] as String;
      final winners = <WorkspaceEdit>[];
      for (final w in raw['winners'] as List) {
        if (w is! Map<String, Object?>) throw bad;
        if (w['field'] == 'deleted') continue;
        try {
          winners.add(
            WorkspaceEdit.fromJson({
              'owner': w['owner'],
              'entry': entry,
              'incarnation': w['incarnation'],
              'field': w['field'],
              'value': w['value'],
              'editedAt': w['editedAt'],
              'device': w['device'],
              'operation': w['operation'],
            }),
          );
        } on FormatException {
          throw bad;
        } on TypeError {
          throw bad;
        }
      }
      for (final w in winners) {
        if (w.ownerId != viewerId || w.incarnation != incarnation) throw bad;
      }
      final createdAt = raw['createdAt'];
      if (createdAt != null && (createdAt is! int || createdAt < 0)) throw bad;
      owned.add(
        BootstrapOwnedEntry(
          entry,
          incarnation,
          winners,
          createdAt: createdAt as int?,
        ),
      );
    }
    return WorkspaceBootstrap._(
      json['revision'] as String,
      List.unmodifiable(owned),
    );
  }
}
