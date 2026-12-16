import 'dart:convert';

import '../organization_contract.dart';
import 'workspace_edit_journal.dart';

/// A user action, not a replacement organization document. An edit can be
/// captured before the entry's server incarnation has been learned. Such an
/// edit is local-only until authenticated reconciliation can bind it safely.
enum OfflineOrganizationAction {
  createTag,
  renameTag,
  deleteTag,
  pin,
  membership,
}

final class OfflineOrganizationIntent {
  OfflineOrganizationIntent({
    required this.action,
    required this.stamp,
    this.entry,
    this.incarnation,
    this.uploadReceipt,
    this.targetCreatedAt,
    this.tag,
    this.value,
  }) {
    bool id(String? key) =>
        key != null &&
        key.trim().isNotEmpty &&
        key.length <= 256 &&
        !RegExp(r'[\x00-\x1f\x7f]').hasMatch(key);
    final valid = switch (action) {
      OfflineOrganizationAction.createTag ||
      OfflineOrganizationAction.renameTag =>
        entry == null &&
            incarnation == null &&
            id(tag) &&
            value is String &&
            (value as String).trim().isNotEmpty,
      OfflineOrganizationAction.deleteTag =>
        entry == null && incarnation == null && id(tag) && value == null,
      OfflineOrganizationAction.pin =>
        id(entry) &&
            (incarnation == null || id(incarnation)) &&
            tag == null &&
            value is bool,
      OfflineOrganizationAction.membership =>
        id(entry) &&
            (incarnation == null || id(incarnation)) &&
            id(tag) &&
            value is bool,
    };
    final receipt = uploadReceipt;
    if (!valid ||
        (targetCreatedAt != null &&
            (entry == null || targetCreatedAt! < 0 || receipt != null)) ||
        (receipt != null &&
            (entry == null || !id(receipt.admission) || !id(receipt.nonce)))) {
      throw const FormatException('Invalid offline organization intent');
    }
  }

  final OfflineOrganizationAction action;
  final EditStamp stamp;
  final String? entry, incarnation, tag;
  final ({String admission, String nonce})? uploadReceipt;
  final int? targetCreatedAt;
  final Object? value;

  Map<String, Object?> toJson() => {
    'action': action.name,
    'entry': entry,
    'incarnation': incarnation,
    'tag': tag,
    'value': value,
    'editedAt': stamp.editedAtMs,
    'device': stamp.deviceId,
    'operation': stamp.operationId,
    if (targetCreatedAt != null) 'targetCreatedAt': targetCreatedAt,
    if (uploadReceipt case final receipt?)
      'uploadReceipt': {'admission': receipt.admission, 'nonce': receipt.nonce},
  };

  factory OfflineOrganizationIntent.fromJson(Map<String, Object?> json) {
    const fields = {
      'action',
      'entry',
      'incarnation',
      'tag',
      'value',
      'editedAt',
      'device',
      'operation',
    };
    final type = OfflineOrganizationAction.values
        .where((v) => v.name == json['action'])
        .firstOrNull;
    final hasReceipt = json.containsKey('uploadReceipt');
    final receipt = json['uploadReceipt'];
    final hasCreatedAt = json.containsKey('targetCreatedAt');
    if (json.length !=
            fields.length + (hasReceipt ? 1 : 0) + (hasCreatedAt ? 1 : 0) ||
        (hasCreatedAt && json['targetCreatedAt'] is! int) ||
        (hasReceipt &&
            (receipt is! Map ||
                receipt.length != 2 ||
                receipt['admission'] is! String ||
                receipt['nonce'] is! String)) ||
        !fields.every(json.containsKey) ||
        type == null ||
        json['editedAt'] is! int ||
        json['device'] is! String ||
        json['operation'] is! String ||
        [
          json['entry'],
          json['incarnation'],
          json['tag'],
        ].any((v) => v != null && v is! String)) {
      throw const FormatException('Malformed offline organization intent');
    }
    return OfflineOrganizationIntent(
      action: type,
      stamp: EditStamp(
        json['editedAt'] as int,
        json['device'] as String,
        json['operation'] as String,
      ),
      entry: json['entry'] as String?,
      incarnation: json['incarnation'] as String?,
      targetCreatedAt: json['targetCreatedAt'] as int?,
      uploadReceipt: receipt is Map
          ? (
              admission: receipt['admission'] as String,
              nonce: receipt['nonce'] as String,
            )
          : null,
      tag: json['tag'] as String?,
      value: json['value'],
    );
  }

  /// Deliberately omit IDs, membership and labels from diagnostic strings.
  @override
  String toString() => 'OfflineOrganizationIntent(redacted)';
}

/// Translate a local optimistic edit into independent, stamped intents. Empty
/// local state means no tags/pins for rendering; it does NOT imply deletes on
/// the server. Missing entry rows in an edited view are not mutation intent.
final class OfflineOrganizationDraft {
  static const maxBytes = 131072;
  static const empty = <String, Object?>{
    'tags': <Object?>[],
    'entries': <Object?>[],
  };

  static List<OfflineOrganizationIntent> plan({
    required Map<String, Object?>? before,
    required Map<String, Object?> after,
    required Set<String> owned,
    required Map<String, String> incarnations,
    required EditStamp Function() stamp,
    Map<String, int> createdAt = const {},
  }) {
    final current = _validated(before ?? empty, owned, exactOwned: false);
    final next = _validated(after, owned, exactOwned: true);
    final oldTags = {for (final tag in current.tags) tag.id: tag.label};
    final newTags = {for (final tag in next.tags) tag.id: tag.label};
    final intents = <OfflineOrganizationIntent>[];
    void add(
      OfflineOrganizationAction action, {
      String? entry,
      String? tag,
      Object? value,
    }) {
      intents.add(
        OfflineOrganizationIntent(
          action: action,
          stamp: stamp(),
          entry: entry,
          incarnation: incarnations[entry],
          targetCreatedAt: incarnations[entry] == null
              ? createdAt[entry]
              : null,
          tag: tag,
          value: value,
        ),
      );
    }

    // Tag deletion cascades membership. Do not send a second edit referring to
    // a retired tag, and do not regard anything absent from an empty baseline as a delete.
    for (final id in oldTags.keys.where((id) => !newTags.containsKey(id))) {
      add(OfflineOrganizationAction.deleteTag, tag: id);
    }
    for (final MapEntry(key: id, value: label) in newTags.entries) {
      if (oldTags[id] == label) continue;
      add(
        oldTags.containsKey(id)
            ? OfflineOrganizationAction.renameTag
            : OfflineOrganizationAction.createTag,
        tag: id,
        value: label,
      );
    }
    for (final row in after['entries']! as List) {
      final id = (row as Map)['entryId'] as String;
      final old = current.preferencesFor(id), edited = next.preferencesFor(id);
      if (old.pinned != edited.pinned) {
        add(OfflineOrganizationAction.pin, entry: id, value: edited.pinned);
      }
      for (final tag
          in old.tagIds.difference(edited.tagIds).where(newTags.containsKey)) {
        add(
          OfflineOrganizationAction.membership,
          entry: id,
          tag: tag,
          value: false,
        );
      }
      for (final tag in edited.tagIds.difference(old.tagIds)) {
        add(
          OfflineOrganizationAction.membership,
          entry: id,
          tag: tag,
          value: true,
        );
      }
    }
    return List.unmodifiable(intents);
  }

  /// Rendered projection: untouched, locally known rows survive a partial
  /// view. Removing a defined tag strips that membership but touches no pin.
  static Map<String, Object?> project({
    Map<String, Object?>? before,
    Map<String, Object?>? after,
    required Set<String> owned,
  }) {
    final current = _validated(before ?? empty, owned, exactOwned: false);
    final next = _validated(
      after ?? before ?? empty,
      owned,
      exactOwned: after != null,
    );
    final updated = {
      for (final row in ((after ?? before ?? empty)['entries']! as List))
        (row as Map)['entryId'] as String,
    };
    final tags = {for (final tag in next.tags) tag.id};
    final entries = <Map<String, Object?>>[];
    for (final id in owned.toList()..sort()) {
      final preference = (updated.contains(id) ? next : current).preferencesFor(
        id,
      );
      final tagIds = preference.tagIds.where(tags.contains).toList()..sort();
      if (preference.pinned || tagIds.isNotEmpty) {
        entries.add({
          'entryId': id,
          'pinned': preference.pinned,
          'tagIds': tagIds,
        });
      }
    }
    return _checkedProjection(next.tags, entries);
  }

  static Map<String, Object?> _checkedProjection(
    Iterable<PersonalTag> tags,
    List<Map<String, Object?>> entries,
  ) {
    final document = <String, Object?>{
      'tags': [
        for (final tag in tags) {'id': tag.id, 'label': tag.label},
      ],
      'entries': entries,
    };
    if (utf8.encode(jsonEncode(document)).length > maxBytes) {
      throw const FormatException('Offline organization projection too large');
    }
    return document;
  }

  /// Rebase pending display intents over a verified baseline refresh. This
  /// never acknowledges or drops an operation. If a definition conflicts,
  /// keep the server's visible definition; its queued edit still needs a
  /// server outcome. Membership never resurrects a deleted definition.
  static Map<String, Object?> overlay({
    required Map<String, Object?> baseline,
    required Iterable<OfflineOrganizationIntent> pending,
    required Set<String> owned,
    required Map<String, String> incarnations,
    required Map<String, String> verifiedUnboundBindings,
  }) {
    final next = _validated(baseline, owned, exactOwned: true);
    final ordered = pending.toList()
      ..sort((a, b) => a.stamp.compareTo(b.stamp));
    final deleted = {
      for (final intent in ordered)
        if (intent.action == OfflineOrganizationAction.deleteTag) intent.tag!,
    };
    final defined = {for (final tag in next.tags) tag.id};
    for (final tag in deleted) {
      if (defined.remove(tag)) next.deleteTag(tag);
    }
    for (final intent in ordered) {
      final tag = intent.tag;
      if (deleted.contains(tag)) continue;
      try {
        switch (intent.action) {
          case OfflineOrganizationAction.createTag:
            if (!defined.contains(tag)) {
              next.createTag(tag!, intent.value! as String);
              defined.add(tag);
            }
          case OfflineOrganizationAction.renameTag:
            if (defined.contains(tag)) {
              next.renameTag(tag!, intent.value! as String);
            }
          default:
            break;
        }
      } on ArgumentError {
        // A conflicting definition stays pending; do not remove anyone's tag.
      }
    }
    for (final intent in ordered) {
      final entry = intent.entry, tag = intent.tag;
      final bound = incarnations[entry];
      if (!owned.contains(entry) ||
          (intent.incarnation != null && bound != intent.incarnation) ||
          (intent.incarnation == null &&
              bound != null &&
              verifiedUnboundBindings[intent.stamp.operationId] != bound)) {
        // An authenticated binding alone does not prove continuity with what
        // an older unbound draft denoted. Keep the intent pending, unpainted.
        continue;
      }
      if (intent.action == OfflineOrganizationAction.pin) {
        next.setPinned(entry!, intent.value! as bool);
      } else if (intent.action == OfflineOrganizationAction.membership &&
          defined.contains(tag)) {
        final tags = {...next.preferencesFor(entry!).tagIds};
        if (intent.value == true) {
          tags.add(tag!);
        } else {
          tags.remove(tag);
        }
        next.setTags(entry, tags);
      }
    }
    final rows = <Map<String, Object?>>[];
    for (final id in owned.toList()..sort()) {
      final preference = next.preferencesFor(id);
      final tags = preference.tagIds.toList()..sort();
      if (preference.pinned || tags.isNotEmpty) {
        rows.add({'entryId': id, 'pinned': preference.pinned, 'tagIds': tags});
      }
    }
    return _checkedProjection(next.tags, rows);
  }

  static OrganizationStore _validated(
    Map<String, Object?> doc,
    Set<String> owned, {
    required bool exactOwned,
  }) {
    if (doc.length != 2 ||
        doc['tags'] is! List ||
        doc['entries'] is! List ||
        utf8.encode(jsonEncode(doc)).length > maxBytes) {
      throw const FormatException('Invalid offline organization draft');
    }
    for (final item in doc['tags']! as List) {
      if (item is! Map ||
          item.length != 2 ||
          item['id'] is! String ||
          item['label'] is! String ||
          (item['label'] as String).trim().replaceAll(RegExp(r'\s+'), ' ') !=
              item['label']) {
        throw const FormatException('Invalid offline tag');
      }
    }
    for (final item in doc['entries']! as List) {
      if (item is! Map ||
          item.length != 3 ||
          item['entryId'] is! String ||
          item['pinned'] is! bool ||
          item['tagIds'] is! List ||
          (exactOwned && !owned.contains(item['entryId']))) {
        throw const FormatException('Invalid offline entry preference');
      }
      final tags = item['tagIds'] as List;
      if (tags.length > OrganizationStore.maxTags ||
          tags.any((id) => id is! String) ||
          tags.toSet().length != tags.length) {
        throw const FormatException('Invalid offline membership');
      }
    }
    return OrganizationStore()
      ..restore({'revision': 0, ...doc, 'ranking': []}, owned);
  }
}
