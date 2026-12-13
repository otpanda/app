import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../offline_totp/base32.dart';
import '../offline_totp/durable_workspace_sync_store.dart';
import '../offline_totp/native_offline_workspace_runtime.dart';
import '../offline_totp/native_workspace_snapshot.dart';
import '../offline_totp/otp_account.dart';
import '../offline_totp/otpauth_uri.dart';
import '../offline_totp/workspace_bootstrap.dart';
import '../offline_totp/workspace_edit_journal.dart';
import '../offline_totp/workspace_metadata_transport.dart';
import '../offline_totp/workspace_sync_nudger.dart';
import '../offline_totp/workspace_sync_pump.dart';
import '../session_contract.dart';

/// Runs the offline edit upload while the local workspace is open. It starts
/// when the workspace becomes ready and unlocked, stops (without deleting any
/// queued edit) when it locks, and retries with backoff. With an empty queue it
/// does nothing.
final class NativeWorkspaceSyncMount {
  NativeWorkspaceSyncMount({
    required this.runtime,
    required this.request,
    this.bootstrap,
    this.upload,
  }) {
    runtime.addListener(_changed);
    _changed();
  }
  final NativeOfflineWorkspaceRuntime runtime;
  final WorkspaceMetadataRequest request;

  /// Fetches the authenticated bootstrap. Null disables the fetch.
  final Future<WorkspaceMetadataReply> Function(String path)? bootstrap;

  /// Sends keys added offline once the server answers. Null disables it.
  final Future<({int status, Map<String, dynamic>? body})> Function(
    String path,
    Map<String, dynamic> body,
  )?
  upload;

  /// Called after keys added offline reached the server, so the app can
  /// refresh its list from the server.
  VoidCallback? onUploaded;
  WorkspaceSyncNudger? _nudger;
  DurableWorkspaceSyncStore? _store;

  /// Queues a rename or account change made while the server is unreachable.
  /// Only entries the viewer owns qualify (their incarnation is known from the
  /// bootstrap, which never includes shared entries). Returns false when the
  /// edit cannot be kept offline, so the caller reports the failure as usual.
  bool queueTextEdit(String entryId, String field, String value) {
    try {
      if (field != 'label' && field != 'account') return false;
      final store = runtime.syncStore, snap = runtime.snapshot;
      if (store == null || snap == null) return false;
      final incarnation = store.incarnations()[entryId];
      if (incarnation == null) return false;
      final index = snap.entries.indexWhere((e) => e.id == entryId);
      if (index < 0 || !snap.entries[index].manage) return false;
      final random = Random.secure();
      final op = [
        for (var i = 0; i < 16; i++)
          random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ].join();
      final edit = WorkspaceEdit(
        ownerId: snap.ownerId,
        entryId: entryId,
        incarnation: incarnation,
        field: field,
        value: value,
        stamp: EditStamp(
          DateTime.now().millisecondsSinceEpoch,
          snap.installId,
          op,
        ),
      );
      final old = snap.entries[index];
      final changed = field == 'label'
          ? old.withText(service: value)
          : old.withText(account: value);
      final entries = [...snap.entries]..[index] = changed;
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
      store.applyLocal(next, [edit]);
      runtime.adoptLocalSnapshot(next);
      nudge();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Pins or unpins an owned entry from the offline view. Queues a 'pinned'
  /// edit and updates the saved pins document in the same transaction.
  bool queuePinned(String entryId, bool pinned) =>
      _queueOrganization(entryId, 'pinned', pinned);

  /// Puts a saved tag on an owned entry, or takes it off. The tag must already
  /// be in the saved document: tags are never created, renamed or deleted
  /// offline.
  bool queueTag(String entryId, String tagId, bool on) =>
      _queueOrganization(entryId, 'tag/$tagId', on);

  bool _queueOrganization(String entryId, String field, bool value) {
    try {
      final store = runtime.syncStore, snap = runtime.snapshot;
      if (store == null || snap == null) return false;
      final incarnation = store.incarnations()[entryId];
      final saved = store.organization();
      final tagId = field.startsWith('tag/') ? field.substring(4) : null;
      if (incarnation == null ||
          saved == null ||
          (tagId != null &&
              !(saved['tags'] as List? ?? const []).any(
                (t) => t is Map && t['id'] == tagId,
              )) ||
          !snap.entries.any((e) => e.id == entryId && e.manage)) {
        return false;
      }
      final random = Random.secure();
      final op = [
        for (var i = 0; i < 16; i++)
          random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ].join();
      final edit = WorkspaceEdit(
        ownerId: snap.ownerId,
        entryId: entryId,
        incarnation: incarnation,
        field: field,
        value: value,
        stamp: EditStamp(
          DateTime.now().millisecondsSinceEpoch,
          snap.installId,
          op,
        ),
      );
      final rows = [
        for (final e in (saved['entries'] as List? ?? const []))
          if (e is Map && e['entryId'] != entryId) Map<String, Object?>.from(e),
      ];
      final old = [
        for (final e in (saved['entries'] as List? ?? const []))
          if (e is Map && e['entryId'] == entryId) e,
      ];
      final prev = old.isEmpty ? const <String, Object?>{} : old.first;
      final tagIds = [
        for (final t in (prev['tagIds'] as List? ?? const []))
          if (t is String && t != tagId) t,
        if (tagId != null && value) tagId,
      ];
      rows.add({
        'entryId': entryId,
        'pinned': tagId == null ? value : prev['pinned'] == true,
        'tagIds': tagIds,
      });
      final record = <String, Object?>{...saved, 'entries': rows};
      store.applyLocal(snap, [
        edit,
      ], alsoInTransaction: () => store.putOrganizationRecord(record));
      runtime.adoptLocalSnapshot(snap);
      nudge();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Codes made from keys stored on this device, in the server's batch format.
  Future<LocalTotpBatchResponse?> localCodes(
    List<String> ids,
    int windowSeconds,
    int fromSeconds,
  ) => runtime.localBatch(
    ids,
    windowSeconds: windowSeconds,
    fromSeconds: fromSeconds,
  );

  /// The saved pins and tags as the same document the server sends, for the
  /// regular screen when the server cannot be reached. Null when none is saved.
  String? savedOrganizationBody() {
    try {
      final saved = runtime.syncStore?.organization();
      if (saved == null) return null;
      return jsonEncode({...saved, 'ranking': const <Object?>[]});
    } catch (_) {
      return null;
    }
  }

  /// Keeps a pins and tags save when the server cannot be reached. [body] is
  /// the same request the server would get. Only pin and tag changes on
  /// entries saved here are kept; anything else (tags created, renamed or
  /// deleted) is refused, and nothing is applied then. True when kept.
  bool saveOrganizationOffline(String body) {
    try {
      final saved = runtime.syncStore?.organization();
      if (saved == null || body.length > 131072) return false;
      final req = jsonDecode(body);
      final doc = req is Map ? req['document'] : null;
      if (doc is! Map) return false;
      Map<String, String> tagsOf(Object? v) => {
        for (final t in (v as List? ?? const []))
          if (t is Map && t['id'] is String && t['label'] is String)
            t['id'] as String: t['label'] as String,
      };
      final before = tagsOf(saved['tags']), after = tagsOf(doc['tags']);
      if (before.length != after.length ||
          before.entries.any((e) => after[e.key] != e.value)) {
        return false;
      }
      final old = {
        for (final e in (saved['entries'] as List? ?? const []))
          if (e is Map && e['entryId'] is String) e['entryId'] as String: e,
      };
      final changes = <(String, String?, bool)>[];
      for (final e in (doc['entries'] as List? ?? const [])) {
        if (e is! Map || e['entryId'] is! String) return false;
        final id = e['entryId'] as String, prev = old[id];
        if (prev == null) continue;
        if (e['pinned'] is bool && e['pinned'] != (prev['pinned'] == true)) {
          changes.add((id, null, e['pinned'] as bool));
        }
        final was = {
          for (final t in (prev['tagIds'] as List? ?? const []))
            if (t is String) t,
        };
        final now = {
          for (final t in (e['tagIds'] as List? ?? const []))
            if (t is String) t,
        };
        for (final t in now.difference(was)) {
          if (!before.containsKey(t)) return false;
          changes.add((id, t, true));
        }
        for (final t in was.difference(now)) {
          changes.add((id, t, false));
        }
      }
      var ok = true;
      for (final c in changes) {
        ok =
            (c.$2 == null
                ? queuePinned(c.$1, c.$3)
                : queueTag(c.$1, c.$2!, c.$3)) &&
            ok;
      }
      return ok;
    } catch (_) {
      return false;
    }
  }

  /// Keeps the last pins and tags the server sent, for owned entries only.
  /// Never throws: offline copy problems must not break the online screen.
  void observeOrganization(String body) {
    try {
      final store = runtime.syncStore, snap = runtime.snapshot;
      if (store == null || snap == null || body.length > 131072) return;
      final doc = jsonDecode(body);
      if (doc is! Map<String, Object?>) return;
      store.saveOrganization(doc, {
        for (final e in snap.entries)
          if (e.manage) e.id,
      });
      reproject();
    } catch (_) {}
  }

  /// Rebuilds the offline view from the journal, so a winner that came from
  /// the server (or another device) shows in the labels, pins and tags here.
  /// Writes only when something actually changed. Never throws.
  void reproject() {
    try {
      final store = runtime.syncStore, snap = runtime.snapshot;
      if (store == null || snap == null) return;
      final p = store.project(snap);
      final before = jsonEncode([snap.toJson(), store.organization()]);
      if (jsonEncode([
            p.snapshot.toJson(),
            p.organization ?? store.organization(),
          ]) ==
          before) {
        return;
      }
      store.commitProjection(p.snapshot, p.organization);
      runtime.adoptLocalSnapshot(p.snapshot);
    } catch (_) {}
  }

  /// Adds keys typed or pasted in the offline view, one otpauth link per line.
  /// Returns null when every key was kept, or a plain-language reason.
  Future<String?> addKeysFromText(String text) async {
    final lines = [
      for (final l in text.split(RegExp(r'[\r\n]+')))
        if (l.trim().isNotEmpty) l.trim(),
    ];
    if (lines.isEmpty) return 'Paste an otpauth:// link first.';
    if (lines.length > 100) return 'Add at most 100 keys at a time.';
    final accounts = <OtpAccount>[];
    for (var i = 0; i < lines.length; i++) {
      try {
        accounts.add(parseOtpauthUri(lines[i]));
      } catch (_) {
        return lines.length == 1
            ? "That doesn't look like a valid authenticator link."
            : 'Link ${i + 1} is not a valid authenticator link. Nothing was added.';
      }
    }
    final ok = await runtime.addKeysOffline(accounts);
    if (ok) nudge();
    return ok
        ? null
        : "This couldn't be saved on this device. Nothing was added.";
  }

  /// One key from the regular add form, kept on this device while the server
  /// cannot be reached. Returns its new entry id, or null when not kept.
  Future<String?> addOneKeyOffline(
    String label,
    String account,
    String secret, [
    String? catalogId,
  ]) async {
    try {
      final before = {
        for (final e in runtime.snapshot?.entries ?? const <ManagedEntry>[])
          e.id,
      };
      final name = account.trim();
      final service = label.trim();
      final a = OtpAccount(
        issuer: service,
        accountName: name.isEmpty ? service : name,
        secret: decodeBase32(secret.replaceAll(RegExp(r'\s'), '')),
      );
      final kept = await runtime.addKeysOffline([a], catalogIds: [catalogId]);
      if (!kept) return null;
      nudge();
      for (final e in runtime.snapshot?.entries ?? const <ManagedEntry>[]) {
        if (!before.contains(e.id)) return e.id;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Changes saved on this device that the server has not confirmed yet.
  int pendingCount() => runtime.pendingChangeCount;

  /// Call after a local edit is queued, and on reconnect.
  void nudge() {
    unawaited(_uploadPending());
    final n = _nudger;
    if (n != null) unawaited(n.nudge());
  }

  Future<void> _uploadPending() async {
    final post = upload;
    if (post == null || runtime.pendingAdds == null) return;
    try {
      final n = await runtime.uploadPendingAdds(post);
      if (n > 0) onUploaded?.call();
    } catch (_) {}
  }

  void _changed() {
    final ready = runtime.syncStore;
    if (ready == null) {
      _stop();
      return;
    }
    if (_nudger != null && _store?.scope == ready.scope) return;
    _stop();
    final store = ready;
    store.onMerged = reproject;
    final transport = WorkspaceMetadataTransport(
      request: request,
      expectedScope: () => store.scope,
      classify: contractRejectionClassifier,
      canEditOwnerFields: (id) {
        final snap = runtime.snapshot;
        if (snap == null) return false;
        return snap.entries.any((e) => e.id == id && e.manage);
      },
    );
    final pump = WorkspaceSyncPump(
      store,
      transport,
      admitted: (scope) =>
          runtime.syncStore?.scope == scope &&
          runtime.phase == NativeOfflineWorkspacePhase.ready,
    );
    _store = store;
    _nudger = WorkspaceSyncNudger(
      pump: pump,
      hasPending: () {
        try {
          return store.pending().isNotEmpty;
        } catch (_) {
          return false;
        }
      },
    );
    unawaited(_bootstrap(store));
    nudge();
  }

  Future<void> _bootstrap(DurableWorkspaceSyncStore store) async {
    final fetch = bootstrap;
    if (fetch == null) return;
    try {
      final reply = await fetch(WorkspaceBootstrap.path);
      // Drop the answer if the workspace changed or locked meanwhile.
      if (_store?.scope != store.scope || runtime.syncStore == null) return;
      if (reply.status != 200) return;
      final owner = runtime.snapshot?.ownerId;
      if (owner == null) return;
      final parsed = WorkspaceBootstrap.parse(reply.body, viewerId: owner);
      store.applyBootstrap(parsed);
    } catch (_) {
      // Offline or refused: the local copy and queue are left as they are.
    }
  }

  void _stop() {
    _nudger?.stop();
    _nudger = null;
    _store = null;
  }

  @visibleForTesting
  bool get running => _nudger != null;

  void dispose() {
    runtime.removeListener(_changed);
    _stop();
  }
}
