import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../offline_totp/base32.dart';
import '../offline_totp/durable_entry_deletes.dart';
import '../offline_totp/durable_workspace_sync_store.dart';
import '../offline_totp/native_offline_workspace_runtime.dart';
import '../offline_totp/native_workspace_snapshot.dart';
import '../offline_totp/organization_drain.dart';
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
    this.organizationRefresh,
    this.upload,
    this.captureForegroundAuthority,
    List<Duration>? retryDelays,
  }) : retryDelays = retryDelays ?? defaultRetryDelays {
    runtime.addListener(_changed);
    _changed();
  }
  final NativeOfflineWorkspaceRuntime runtime;
  final WorkspaceMetadataRequest request;
  final bool Function() Function()? captureForegroundAuthority;

  bool _logoutSuspended = false;
  final _writesInFlight = <Future<void>>{};

  /// How long to wait before trying the queue again while work is still pending.
  /// The last value repeats, so a queue that cannot drain never gives up while
  /// the app is in the foreground (app#719).
  static const defaultRetryDelays = [
    Duration(seconds: 2),
    Duration(seconds: 10),
    Duration(seconds: 60),
    Duration(minutes: 5),
  ];
  final List<Duration> retryDelays;
  Timer? _pendingRetry;
  int _retryAttempt = 0;

  /// Set while the mount has no usable workspace. A pass already in flight when
  /// the app goes away must not re-arm the retry after [_stop] cancelled it, or
  /// the chain keeps running in the background (app#720 review).
  bool _stopped = false;

  /// True while anything this device owes the server is still queued: edits,
  /// unsent adds, organization intents and queued deletions.
  bool _hasPendingWork() {
    try {
      if (runtime.pendingChangeCountStrict > 0) {
        _queueReadable();
        return true;
      }
      final queued = runtime.entryDeletes?.pending().isNotEmpty ?? false;
      _queueReadable();
      return queued;
    } catch (_) {
      // A queue that cannot be read back is not an empty queue. Saying "nothing
      // to do" here would stop the retries that are the only thing that will
      // ever drain it, and drop the change without a word (app#719).
      _queueUnreadable();
      return true;
    }
  }

  /// True while the offline queue cannot be read back on this device. Nothing
  /// is dropped: the records are still on disk, and every pass retries them.
  bool get queueUnreadable => _queueUnreadableFlag;
  bool _queueUnreadableFlag = false;

  /// Called the first time a pass finds the queue unreadable, so the owner
  /// hears that their offline changes are still waiting and not lost.
  void Function()? onQueueUnreadable;

  void _queueUnreadable() {
    if (_queueUnreadableFlag) return;
    _queueUnreadableFlag = true;
    try {
      onQueueUnreadable?.call();
    } catch (_) {}
  }

  void _queueReadable() {
    _queueUnreadableFlag = false;
  }

  /// A pass can stop without sending anything - the workspace is not ready, the
  /// session is paused, the server answered 429/5xx - and nothing else would
  /// bring it back while the app stays open. Retry on a bounded backoff instead
  /// of waiting for an event that may never come (app#719).
  void _schedulePendingRetry() {
    if (_pendingRetry != null || _logoutSuspended || _stopped) return;
    // Only ever arm while the app is actually in the foreground with a usable
    // workspace. A pass that finishes after the app went away must not restart
    // the chain.
    if (!_foregroundAuthority()()) return;
    final delay = retryDelays[_retryAttempt.clamp(0, retryDelays.length - 1)];
    _pendingRetry = Timer(delay, () {
      _pendingRetry = null;
      if (_logoutSuspended || _stopped) return;
      if (!_foregroundAuthority()()) {
        _retryAttempt = 0;
        return;
      }
      if (!_hasPendingWork()) {
        _retryAttempt = 0;
        return;
      }
      _retryAttempt++;
      nudge();
      _schedulePendingRetry();
    });
  }

  bool Function() _foregroundAuthority() {
    final captured = captureForegroundAuthority?.call() ?? () => true;
    return () => !_logoutSuspended && captured();
  }

  Future<T> _trackWriter<T>(Future<T> operation) {
    late final Future<void> marker;
    marker = operation.then<void>((_) {}, onError: (Object _) {}).whenComplete(
      () {
        _writesInFlight.remove(marker);
      },
    );
    _writesInFlight.add(marker);
    return operation;
  }

  /// Stop new local writers, invalidate existing dispatch leases and await
  /// their settlements. A timeout means cleanup is still pending; it is
  /// never permission to close/remove a file a writer could still touch.
  Future<bool> suspendAndDrainForConfirmedLogout({
    required Duration timeout,
  }) async {
    _logoutSuspended = true;
    _stop();
    try {
      await Future.wait(_writesInFlight.toList()).timeout(timeout);
      return _writesInFlight.isEmpty;
    } on TimeoutException {
      return false;
    }
  }

  /// An explicit, natively staged successor may use a new database only.
  /// Never resume the suspended pump while it still holds the prior store.
  bool resumeForExplicitLogoutSuccessor() {
    if (!_logoutSuspended) return true;
    if (_store != null ||
        runtime.snapshot != null ||
        _writesInFlight.isNotEmpty) {
      return false;
    }
    _logoutSuspended = false;
    return true;
  }

  // Pause the operation pump without touching the mounted presentation.
  void foregroundAway() => _stop();

  void _cancelPendingRetry() {
    _pendingRetry?.cancel();
    _pendingRetry = null;
  }
  void foregroundRestored() {
    _changed();
    if (_uploadingOrganizationPass && _store != null) {
      _organizationPassRequested = true;
    }
  }

  /// Fetches the authenticated bootstrap. Null disables the fetch.
  final Future<WorkspaceMetadataReply> Function(String path)? bootstrap;

  /// Fetches the authoritative organization document for conflict recovery.
  /// The bridge must return a live reply, not an offline cache fallback.
  final Future<WorkspaceMetadataReply> Function()? organizationRefresh;

  /// Sends keys added offline once the server answers. Null disables it.
  final Future<({int status, Map<String, dynamic>? body})> Function(
    String path,
    Map<String, dynamic> body,
  )?
  upload;

  /// Called after keys added offline reached the server, so the app can
  /// refresh its list from the server.
  VoidCallback? onUploaded;

  /// Called when the server proved queued pin/tag edits irreconcilable and
  /// they were rolled back locally; the count is how many edits were lost.
  /// The app warns the user; ordinary syncs never call this.
  void Function(int count)? onOrganizationRollback;
  void Function(String body)? onOrganizationReconciled;
  WorkspaceSyncNudger? _nudger;
  DurableWorkspaceSyncStore? _store;
  bool _uploadingOrganizationPass = false;
  bool _organizationPassRequested = false;
  bool _bootstrapHadSnapshot = false;

  /// Queues a rename or account change made while the server is unreachable.
  /// Only entries the viewer owns qualify (their incarnation is known from the
  /// bootstrap, which never includes shared entries). Returns false when the
  /// edit cannot be kept offline, so the caller reports the failure as usual.
  bool queueTextEdit(String entryId, String field, String value) {
    if (_logoutSuspended || !runtime.canPresentOrEdit) return false;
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

  /// Hides an owned entry and queues its deletion when the server cannot be
  /// reached. Deleting is a soft delete, so the entry leaves the list at once
  /// and the record keeps the incarnation it was queued against. Returns false
  /// when the deletion cannot be kept, so the caller reports the failure as
  /// usual.
  bool queueDelete(String entryId) {
    if (_logoutSuspended || !runtime.canPresentOrEdit) return false;
    try {
      final store = runtime.syncStore,
          snap = runtime.snapshot,
          deletes = runtime.entryDeletes;
      if (store == null || snap == null || deletes == null) return false;
      final index = snap.entries.indexWhere((e) => e.id == entryId);
      if (index < 0 || !snap.entries[index].manage) return false;
      // An entry added offline and not uploaded yet never reached the server, so
      // there is nothing there to delete: drop the pending add instead.
      if (runtime.pendingAddIds.contains(entryId)) {
        final entries = [...snap.entries]..removeAt(index);
        // Dropping the add is the deletion; the entry's seed stays in custody
        // and leaves through the same OFF discard as any other unsynced key.
        runtime.pendingAdds?.remove([entryId]);
        try {
          runtime.adoptLocalSnapshot(
            NativeWorkspaceSnapshot(
              ownerId: snap.ownerId,
              installId: snap.installId,
              epoch: snap.epoch,
              savedAtMs: snap.savedAtMs,
              entries: entries,
              codes: snap.codes.where((c) => c.entryId != entryId),
              sources: snap.sources,
              unassigned: snap.unassigned,
            ),
          );
        } catch (_) {
          // The add is already gone, so the entry cannot upload. A stale view
          // is repaired by the next projection rather than reported as a
          // failure the caller would read as "nothing happened".
        }
        return true;
      }
      final incarnation = store.incarnations()[entryId];
      if (incarnation == null) return false;
      final random = Random.secure();
      final op = [
        for (var i = 0; i < 16; i++)
          random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ].join();
      final queued = deletes.queue(
        entryId: entryId,
        incarnation: incarnation,
        stamp: EditStamp(
          DateTime.now().millisecondsSinceEpoch,
          snap.installId,
          op,
        ),
      );
      if (!queued) return false;
      // The stored snapshot keeps the entry; the projection hides it from here.
      runtime.invalidateDeleteProjection();
      nudge();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Pins or unpins an owned entry from the offline view. Queues the edit in
  /// the durable organization outbox with its original stamp; it replays when
  /// connectivity returns. Works with no prior server data (clean slate).
  bool queuePinned(String entryId, bool pinned) =>
      _queueOrganization(entryId, 'pinned', pinned);

  /// Puts a tag on an owned entry, or takes it off. The tag may be one queued
  /// offline and not yet on the server: membership replays after its create.
  bool queueTag(String entryId, String tagId, bool on) =>
      _queueOrganization(entryId, 'tag/$tagId', on);

  bool _queueOrganization(String entryId, String field, bool value) {
    if (_logoutSuspended || !runtime.canPresentOrEdit) return false;
    try {
      final outbox = runtime.organizationOutbox, snap = runtime.snapshot;
      if (outbox == null || snap == null) return false;
      final owned = _ownedEntryIds();
      if (!owned.contains(entryId)) return false;
      final tagId = field.startsWith('tag/') ? field.substring(4) : null;
      final incs =
          runtime.syncStore?.incarnations() ?? const <String, String>{};
      final current = outbox.projection(owned);
      // Membership needs a tag that exists: confirmed in the projection or
      // with its create still queued locally.
      if (tagId != null &&
          !(current['tags'] as List? ?? const []).any(
            (t) => t is Map && t['id'] == tagId,
          )) {
        return false;
      }
      final rows = [
        for (final e in (current['entries'] as List? ?? const []))
          if (e is Map && e['entryId'] != entryId) Map<String, Object?>.from(e),
      ];
      final old = [
        for (final e in (current['entries'] as List? ?? const []))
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
      final intents = outbox.applyDraft(
        expected: current,
        draft: {'tags': current['tags'] ?? const <Object?>[], 'entries': rows},
        owned: owned,
        incarnations: incs,
        draftIncarnations: incs,
        stamp: () => _newStamp(snap),
        createdAt: _creationProof(snap),
      );
      if (intents.isEmpty) return true;
      _nudgeOrganization();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// The admitted snapshot's manage capability is issued for owned entries.
  /// It permits keeping a local draft before bootstrap; it never supplies
  /// the incarnation or lineage proof needed to replay that draft.
  Set<String> _ownedEntryIds() => {
    for (final entry in runtime.snapshot?.entries ?? const <ManagedEntry>[])
      if (entry.manage) entry.id,
  };

  Map<String, int> _creationProof(NativeWorkspaceSnapshot snapshot) => {
    for (final e in snapshot.entries)
      if (e.manage && e.createdAt != null) e.id: e.createdAt!,
  };

  EditStamp _newStamp(NativeWorkspaceSnapshot snap) {
    final random = Random.secure();
    final op = [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    return EditStamp(DateTime.now().millisecondsSinceEpoch, snap.installId, op);
  }

  /// The current pins and tags view as the same document shape the server
  /// sends: confirmed state plus queued offline edits (the optimistic
  /// projection), so the screen shows pending work. Null when unavailable.
  String? savedOrganizationBody() => captureOrganizationProjection()?.body;

  /// A projected draft is valid only against the observed local document,
  /// the same mounted database, and the same entry incarnations.
  ({
    String body,
    Set<String> ownedIds,
    bool optimistic,
    bool Function(String)? enqueue,
  })?
  captureOrganizationProjection() {
    if (!runtime.canPresentOrEdit) return null;
    try {
      final outbox = runtime.organizationOutbox, snap = runtime.snapshot;
      if (outbox == null || snap == null) return null;
      final owned = _ownedEntryIds();
      final projection = outbox.projection(owned);
      final revision = outbox.projectionRevision();
      final incarnations = runtime.syncStore?.incarnations();
      final createdAt = _creationProof(snap);
      return (
        body: jsonEncode({
          'revision': revision,
          ...projection,
          'ranking': const <Object?>[],
        }),
        ownedIds: Set.unmodifiable(owned),
        optimistic: outbox.hasOptimisticProjection,
        enqueue: incarnations == null
            ? null
            : (body) {
                final currentOutbox = runtime.organizationOutbox;
                final currentSnapshot = runtime.snapshot;
                final currentOwned = _ownedEntryIds();
                if (currentOutbox == null ||
                    currentSnapshot == null ||
                    !identical(currentOutbox.database, outbox.database) ||
                    currentOwned.length != owned.length ||
                    !owned.containsAll(currentOwned)) {
                  return false;
                }
                final currentCreatedAt = _creationProof(currentSnapshot);
                if (owned.any((id) => createdAt[id] != currentCreatedAt[id])) {
                  return false;
                }
                return _saveOrganizationOffline(
                  body,
                  observed: projection,
                  observedIncarnations: incarnations,
                );
              },
      );
    } catch (_) {
      return null;
    }
  }

  /// Keeps a pins and tags save when the server cannot be reached. [body] is
  /// the same request the server would get. The whole document is queued as
  /// stamped intents in the outbox, including tags created, renamed or
  /// deleted offline; they replay when connectivity returns. True when kept.
  bool saveOrganizationOffline(String body) => _saveOrganizationOffline(body);

  bool _saveOrganizationOffline(
    String body, {
    Map<String, Object?>? observed,
    Map<String, String>? observedIncarnations,
  }) {
    if (_logoutSuspended) return false;
    if (!runtime.canPresentOrEdit) return false;
    try {
      final outbox = runtime.organizationOutbox, snap = runtime.snapshot;
      if (outbox == null || snap == null || body.length > 131072) return false;
      final req = jsonDecode(body);
      final doc = req is Map ? req['document'] : null;
      if (doc is! Map) return false;
      final owned = _ownedEntryIds();
      final incs =
          runtime.syncStore?.incarnations() ?? const <String, String>{};
      final queued = outbox.applyDraft(
        expected: observed ?? outbox.projection(owned),
        draft: {
          'tags': doc['tags'] ?? const <Object?>[],
          // Rows for entries unknown locally are not queued.
          'entries': [
            for (final e in (doc['entries'] as List? ?? const []))
              if (e is Map && owned.contains(e['entryId'])) e,
          ],
        },
        owned: owned,
        incarnations: incs,
        draftIncarnations: observedIncarnations ?? incs,
        stamp: () => _newStamp(snap),
        createdAt: _creationProof(snap),
      );
      if (queued.isNotEmpty) _nudgeOrganization();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Records the last pins and tags the server sent as the confirmed
  /// baseline; queued offline edits stay pending and are reprojected in the
  /// same transaction. Never throws: offline copy problems must not break the
  /// online screen.
  void observeOrganization(String body) {
    if (!runtime.canPresentOrEdit) return;
    _observeOrganization(body);
  }

  bool _observeOrganization(
    String body, {
    String? reconciledOperationId,
    bool publishConfirmed = false,
  }) {
    if (_logoutSuspended) return false;
    try {
      final outbox = runtime.organizationOutbox,
          store = runtime.syncStore,
          snap = runtime.snapshot;
      if (outbox == null ||
          store == null ||
          snap == null ||
          body.length > 131072) {
        return false;
      }
      final doc = jsonDecode(body);
      if (doc is! Map<String, Object?> ||
          doc['revision'] is! int ||
          doc['tags'] is! List ||
          doc['entries'] is! List ||
          (doc['entries'] as List).any(
            (e) => e is! Map || e['entryId'] is! String,
          )) {
        return false;
      }
      final owned = _ownedEntryIds();
      final applied = outbox.refreshBaseline(
        revision: doc['revision'] as int,
        document: {
          'tags': doc['tags'],
          // Entries unknown locally are left out of the baseline; the next
          // bootstrap or refresh picks them up.
          'entries': [
            for (final e in (doc['entries'] as List))
              if (e is Map && owned.contains(e['entryId'])) e,
          ],
        },
        owned: owned,
        incarnations: store.incarnations(),
        reconciledOperationId: reconciledOperationId,
      );
      if (applied) {
        if (reconciledOperationId != null || publishConfirmed) {
          onOrganizationReconciled?.call(body);
        }
        // Publish the organization change without feeding the new baseline
        // back into the legacy journal's pin/tag projection.
        runtime.adoptLocalSnapshot(snap);
      }
      return applied;
    } catch (_) {
      return false;
    }
  }

  /// Rebuilds the offline view from the journal, so a winner that came from
  /// the server (or another device) shows in the labels, pins and tags here.
  /// Writes only when something actually changed. Never throws.
  void reproject() {
    if (_logoutSuspended) return;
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
  Future<String?> addKeysFromText(String text) =>
      _trackWriter(_addKeysFromText(text));

  Future<String?> _addKeysFromText(String text) async {
    final current = _foregroundAuthority();
    if (!current() || !runtime.canPresentOrEdit) {
      return 'This could not be saved on this device. Nothing was added.';
    }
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
    final ok = await runtime.addKeysOffline(accounts, isCurrent: current);
    if (ok && current()) nudge();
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
  ]) => _trackWriter(_addOneKeyOffline(label, account, secret, catalogId));

  Future<String?> _addOneKeyOffline(
    String label,
    String account,
    String secret,
    String? catalogId,
  ) async {
    final current = _foregroundAuthority();
    if (!current() || !runtime.canPresentOrEdit) return null;
    try {
      final name = account.trim();
      final service = label.trim();
      final a = OtpAccount(
        issuer: service,
        accountName: name.isEmpty ? service : name,
        secret: decodeBase32(secret.replaceAll(RegExp(r'\s'), '')),
      );
      String? stagedId;
      final kept = await runtime.addKeysOffline(
        [a],
        catalogIds: [catalogId],
        isCurrent: current,
        onStaged: (ids) => stagedId = ids.single,
      );
      if (!kept) return null;
      if (current()) nudge();
      return stagedId;
    } catch (_) {
      return null;
    }
  }

  /// Changes saved on this device that the server has not confirmed yet.
  int pendingCount() => runtime.pendingChangeCount;

  /// Call after a local edit is queued, and on reconnect.
  void nudge() {
    if (_logoutSuspended) return;
    unawaited(_trackWriter(_uploadPending()));
    final n = _nudger;
    if (n != null) unawaited(_trackWriter(n.nudge()));
  }

  void _nudgeOrganization() {
    // The active pass can already have captured the old intent list.
    // Coalesce one follow-up, even if the connection never drops again.
    if (_uploadingOrganizationPass) _organizationPassRequested = true;
    nudge();
  }

  /// A verified reconnect deserves a pass even if the last offline attempt
  /// is still returning. Coalesce reconnects during that attempt into one.
  void connectionRestored() {
    if (_uploadingOrganizationPass) {
      _organizationPassRequested = true;
    } else {
      nudge();
    }
  }

  Future<void> _uploadPending() async {
    final allowed = _foregroundAuthority();
    if (!allowed() ||
        _uploadingOrganizationPass ||
        runtime.organizationOutbox == null) {
      // Nothing was attempted. If there is still work, keep asking.
      if (_hasPendingWork()) _schedulePendingRetry();
      return;
    }
    _uploadingOrganizationPass = true;
    try {
      final post = upload;
      if (post != null && runtime.pendingAdds != null) {
        try {
          final n = await runtime.uploadPendingAdds(post, isCurrent: allowed);
          if (allowed() && n > 0) onUploaded?.call();
        } catch (_) {}
      }
      if (allowed()) await _drainOrganization(allowed);
      if (allowed()) await _drainDeletes(allowed);
    } finally {
      _uploadingOrganizationPass = false;
      if (_organizationPassRequested) {
        _organizationPassRequested = false;
        if (_store != null) nudge();
      }
      if (_hasPendingWork()) {
        _schedulePendingRetry();
      } else {
        _retryAttempt = 0;
      }
    }
  }

  /// Re-reads the server's list now and rebuilds the offline snapshot from it.
  ///
  /// Codes come from that snapshot, so a change the server made - a restore, a
  /// delete that took effect, a key added elsewhere - is invisible until the
  /// snapshot is rebuilt. That used to happen only on the next admission, which
  /// is why a restored entry stayed out of the list until the app was switched
  /// away and back (app#723). Returns whether the snapshot was rebuilt.
  ///
  /// The live five-endpoint read is preferred: the bootstrap carries no entry
  /// fields and drops shared entries, so it can refresh winners but can never add
  /// or remove an entry. The bootstrap stays as the fallback.
  Future<bool> refreshFromServer() {
    final running = _refreshRun;
    if (running != null) return running;
    final next = _refreshOnce();
    _refreshRun = next;
    return next.whenComplete(() {
      if (identical(_refreshRun, next)) _refreshRun = null;
    });
  }

  /// Refetches the bootstrap alone - winners, pins, tags - for a probe that says
  /// only the organization area moved (app#725). Entries' winner state arrives
  /// in the bootstrap, so a pin or tag edit from another device is invisible
  /// without it even though no entry changed.
  Future<bool> refreshOrganizationFromServer() async {
    final store = _store;
    if (store == null) return false;
    final rebuilt = await _bootstrap(store);
    if (rebuilt) {
      runtime.invalidateDeleteProjection();
      await runtime.refreshLocalCodes();
    }
    return rebuilt;
  }

  Future<bool>? _refreshRun;

  Future<bool> _refreshOnce() async {
    final store = _store;
    if (store == null) return false;
    final live = liveSnapshot;
    if (live != null) {
      final removals = _localRemovals;
      final next = await live();
      // A read that started before a local removal describes a moment when the
      // server still had the entry, so adopting it would flash the entry back
      // into the list right after the delete was confirmed. Drop it; the next
      // hint or refresh reads again (app#724 review).
      if (next != null && removals != _localRemovals) return false;
      if (next != null && identical(_store, store)) {
        _adoptLiveSnapshot(store, next);
        return true;
      }
    }
    final rebuilt = await _bootstrap(store);
    if (rebuilt) {
      runtime.invalidateDeleteProjection();
      await runtime.refreshLocalCodes();
    }
    return rebuilt;
  }

  /// Puts a fresh live read in place of the held snapshot.
  ///
  /// Two things must survive the replacement: keys added offline that the server
  /// does not know yet, and pending offline edits, which are projected over the
  /// server copy exactly as they are on an admission. Queued deletes keep their
  /// entry hidden through the delete projection, so a delete that has not been
  /// confirmed does not flash back into the list.
  void _adoptLiveSnapshot(DurableWorkspaceSyncStore store, NativeWorkspaceSnapshot next) {
    try {
      final pending = runtime.pendingAddIds;
      final held = runtime.snapshot;
      final entries = [
        ...next.entries,
        if (held != null)
          for (final e in held.entries)
            if (pending.contains(e.id) &&
                !next.entries.any((n) => n.id == e.id))
              e,
      ];
      final merged = NativeWorkspaceSnapshot(
        ownerId: next.ownerId,
        installId: next.installId,
        epoch: next.epoch,
        savedAtMs: next.savedAtMs,
        entries: entries,
        codes: next.codes,
        sources: next.sources,
        unassigned: next.unassigned,
      );
      final projected = store.project(merged);
      // A rebuild that found nothing new must not rewrite the snapshot or churn
      // the view: compare everything but the read's own timestamp, against the
      // row the store holds rather than the runtime's view - that view hides
      // entries with a queued delete, so comparing with it would rewrite on every
      // pass while a delete waits (app#724 review).
      if (_shape(storedSnapshot(store)) != _shape(projected.snapshot)) {
        store.commitProjection(projected.snapshot, projected.organization);
        runtime.adoptLocalSnapshot(projected.snapshot);
      }
      runtime.invalidateDeleteProjection();
      unawaited(runtime.refreshLocalCodes());
    } catch (_) {
      // A snapshot that cannot be adopted leaves the held one in place.
    }
  }

  /// The snapshot the store holds, or an empty one when the row is missing or
  /// unreadable, so a missing row always looks different from a rebuilt list.
  static NativeWorkspaceSnapshot storedSnapshot(DurableWorkspaceSyncStore store) {
    final row = store.edits.database.read('snapshot', 'ui');
    if (row != null) {
      try {
        return NativeWorkspaceSnapshot.fromJson(row);
      } catch (_) {}
    }
    return NativeWorkspaceSnapshot(
      ownerId: '',
      installId: '',
      epoch: -1,
      savedAtMs: 0,
      entries: const [],
      codes: const [],
      sources: const [],
      unassigned: const [],
    );
  }

  /// The snapshot's content without the timestamp of the read that produced it,
  /// so two reads of the same list compare equal.
  static String _shape(NativeWorkspaceSnapshot snapshot) {
    final json = Map<String, Object?>.from(snapshot.toJson())..remove('savedAt');
    return jsonEncode(json);
  }

  /// One live read of the server's five lists, as a workspace snapshot. Null in
  /// builds without a workspace read.
  Future<NativeWorkspaceSnapshot?> Function()? liveSnapshot;

  /// How many entries this device has dropped locally after a confirmed delete.
  int get localRemovals => _localRemovals;

  /// Adopts a list the Codes controller just read, so one realtime hint costs
  /// one read instead of the controller reading here and this mount reading
  /// again (app#725). The scope comes from the held snapshot: a read for another
  /// owner is ignored, and so is one that began before a local removal.
  void adoptLiveRead(LiveWorkspaceRead read) {
    final store = runtime.syncStore;
    final held = runtime.snapshot;
    if (store == null || held == null) return;
    // The whole scope, not only the owner: the same owner admitted again (a sign
    // out and back in, or a rotated key) is a different workspace, and a read
    // taken before that must not be adopted into the new one.
    if (held.ownerId != read.ownerId ||
        held.installId != read.installId ||
        held.epoch != read.epoch ||
        read.removals != _localRemovals) {
      return;
    }
    _adoptLiveSnapshot(
      store,
      NativeWorkspaceSnapshot(
        ownerId: read.ownerId,
        installId: read.installId,
        epoch: read.epoch,
        savedAtMs: read.savedAtMs,
        entries: read.entries,
        codes: read.codes,
        sources: read.sources,
        unassigned: read.unassigned,
      ),
    );
  }

  /// How many entries this device has dropped locally after a confirmed delete.
  /// A live read that began before one of them cannot be trusted to describe the
  /// list afterwards.
  int _localRemovals = 0;

  /// Records a deletion the server confirmed: the entry leaves the stored
  /// snapshot at once, then the snapshot is rebuilt from the server.
  ///
  /// The local drop comes first on purpose. The rebuild is a network read that
  /// can fail, and until it succeeds the stored snapshot would still list the
  /// entry, so Codes would show a key the server no longer has (app#723
  /// review). This is the same step the offline drain takes when the server
  /// confirms a queued delete.
  Future<void> confirmEntryDeleted(String entryId) async {
    forgetDeletedEntry(entryId);
    await refreshFromServer();
  }

  /// Drops one entry from the local snapshot and the delete projection, with no
  /// network. Safe when nothing is mounted.
  ///
  /// The stored row is not enough: Codes read the runtime's in-memory snapshot,
  /// which is only replaced by an open or an adopt, and the projection can only
  /// rewrite fields of the entries it already holds. So the reduced snapshot is
  /// adopted here, or the entry comes straight back (app#724 review).
  void forgetDeletedEntry(String entryId) {
    _localRemovals++;
    try {
      final store = runtime.syncStore;
      if (store != null && store.forgetEntry(entryId)) {
        final row = store.edits.database.read('snapshot', 'ui');
        if (row != null) {
          try {
            runtime.adoptLocalSnapshot(NativeWorkspaceSnapshot.fromJson(row));
          } catch (_) {
            // The projection below still hides it; the next open re-reads the row.
          }
        }
      }
    } catch (_) {}
    runtime.invalidateDeleteProjection();
    unawaited(runtime.refreshLocalCodes());
  }

  /// Restores an entry whose deletion is still queued on this device: the
  /// record is marked as a restore the owner asked for and the projection brings
  /// the entry back at once, with no network.
  ///
  /// The record is kept rather than dropped, because it is the only durable
  /// proof that the delete might already have left the device. The drain
  /// resolves it: a delete that never went is dropped, and one that did is undone
  /// on the server (app#715, app#718 review). Returns false when there is no
  /// queued delete for this entry, so the caller falls back to the server route.
  bool restoreQueuedDelete(String entryId) {
    if (_logoutSuspended || !runtime.canPresentOrEdit) return false;
    try {
      final deletes = runtime.entryDeletes;
      if (deletes == null) return false;
      if (deletes.forEntry(entryId) == null) return false;
      if (!deletes.setRestoreRequested(entryId)) return false;
      runtime.invalidateDeleteProjection();
      unawaited(runtime.refreshLocalCodes());
      nudge();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Confirms a queued deletion with the server. Returns the HTTP status and
  /// whether the body confirmed it, or status 0 when the server could not be
  /// reached. Null in builds without a bridge.
  Future<({int status, bool ok})> Function(String entryId)? deleteRemote;

  /// Undoes a deletion on the server. Used when the owner restores an entry
  /// while its queued delete was already on its way (app#715). The status is
  /// kept because 404 means there is nothing to undo (the delete never reached
  /// the server) while a network failure or a 5xx has to be retried. Null in
  /// builds without a bridge.
  Future<({int status, bool ok})> Function(String entryId)? restoreRemote;

  /// Replays queued deletions and the restores that were asked for while they
  /// were queued. A confirmed delete clears its record; a 404 also confirms it
  /// because the owner delete is not idempotent; a record whose entry no longer
  /// exists, or now carries a different incarnation, is dropped so a recreated
  /// key is never deleted by a stale intent. A refusal (400, 403) drops the
  /// record and warns only after [maxConsecutiveRefusals] in a row, on the
  /// delete and on the restore alike. Anything else keeps the record and moves
  /// on to the next one.
  Future<void> _drainDeletes(bool Function() allowed) async {
    final deletes = runtime.entryDeletes;
    final remote = deleteRemote;
    if (deletes == null || remote == null) return;
    final List<PendingEntryDelete> queued;
    try {
      queued = deletes.pending();
      _queueReadable();
    } catch (_) {
      // Surfaced, and the records stay where they are: the next pass reads them
      // again. Dropping them here would delete the owner's intent silently.
      _queueUnreadable();
      return;
    }
    var changed = false;
    for (final record in queued) {
      if (!allowed() || _logoutSuspended) break;
      // The owner asked for this entry back. The delete may or may not have been
      // sent, so the server is asked to restore either way: a live entry comes
      // back as restored:false, a binned one is brought back, and a 404 means
      // there was nothing to undo. Only a failure to reach the server keeps the
      // record for the next pass, so a crash or a refusal cannot strand it.
      if (record.restoreRequested) {
        final undo = restoreRemote;
        if (undo == null) break;
        final reply = await undo(record.entryId);
        if (reply.ok || reply.status == 404) {
          // Re-read: the owner may have deleted the entry again while the undo
          // was in flight, which clears the mark. That new delete must stand, so
          // the record is only dropped when nothing asked to keep it.
          final after = deletes.forEntry(record.entryId);
          if (after == null || after.restoreRequested) {
            deletes.clear(record.entryId);
            changed = true;
          }
        } else if (_refusal(reply.status)) {
          // The same policy as the delete itself: a run of refusals means the
          // undo will never be accepted, so the record is dropped and the owner
          // is told the key could not be restored instead of this retrying for
          // ever behind their back. The entry stays in Recently deleted.
          if (deletes.countRefusal(record.entryId) >= maxConsecutiveRefusals) {
            deletes.clear(record.entryId);
            changed = true;
            onRestoreDropped?.call(record.entryId);
          }
        } else {
          deletes.resetRefusals(record.entryId);
        }
        continue;
      }
      final store = runtime.syncStore;
      // An unreadable store proves nothing about the entry, so the pass stops
      // and every record stays. Only a readable store can drop one.
      if (store == null) break;
      final Map<String, String> incarnations;
      try {
        incarnations = store.incarnations();
      } catch (_) {
        break;
      }
      final current = incarnations[record.entryId];
      if (current != record.incarnation) {
        deletes.clear(record.entryId);
        changed = true;
        continue;
      }
      final reply = await remote(record.entryId);
      if ((reply.status == 200 && reply.ok) || reply.status == 404) {
        // A restore that landed while this delete was in flight must win: the
        // record is re-read, and if it now asks for a restore the server has to
        // undo the delete it just confirmed.
        final after = deletes.forEntry(record.entryId);
        if (after != null && after.restoreRequested) {
          final undo = restoreRemote;
          final undoReply = undo == null
              ? null
              : await undo(record.entryId);
          if (undoReply != null && (undoReply.ok || undoReply.status == 404)) {
            final latest = deletes.forEntry(record.entryId);
            if (latest == null || latest.restoreRequested) {
              deletes.clear(record.entryId);
            }
          }
        } else {
          deletes.clear(record.entryId);
          // The server took the delete and nothing asks for the entry back. The
          // stored snapshot still lists it and a rebuild can fail on a flaky
          // link, so it is dropped here rather than left to reappear (app#723
          // review). Not before the undo path: there the entry is coming back.
          forgetDeletedEntry(record.entryId);
        }
        changed = true;
        continue;
      }
      if (_refusal(reply.status)) {
        // This status can mean the intent will never be accepted, and it can
        // also be an edge block or a body the edge truncated. One reply is not
        // enough to throw the owner's intent away, so the record counts the run
        // and only a full run drops it - then the owner is told through the
        // existing "some offline changes couldn't be synced" warning, and for a
        // delete the entry visibly comes back (Dec 7 decision, app#719).
        if (deletes.countRefusal(record.entryId) >= maxConsecutiveRefusals) {
          deletes.clear(record.entryId);
          changed = true;
          onDeleteDropped?.call(record.entryId);
        }
        continue;
      }
      // 401, 409, 422, 429, 5xx and an unreachable server keep this record for
      // the next pass, and the remaining records still get their turn. The run
      // of refusals ends here: this reply was not a refusal.
      deletes.resetRefusals(record.entryId);
    }
    if (changed) runtime.invalidateDeleteProjection();
  }

  /// How many refusals in a row drop a record. One refusal is not evidence: 400
  /// is what the edge returns for a body it truncated, and 403 is what a WAF
  /// block looks like, and both can pass on the next attempt (app#722 review).
  static const maxConsecutiveRefusals = 3;

  /// The statuses that can mean the request itself will never be accepted.
  /// Deliberately not here: 409 is returned only for a zero-change delete of a
  /// still-live entry, which means the caller lost a race and a retry is exactly
  /// what resolves it (api `entry-manage-http.js`); 422 is never produced by the
  /// route; 401, 429, 5xx and an unreachable server are plainly transient.
  static bool _refusal(int status) => status == 400 || status == 403;

  /// Called when a queued deletion was dropped because the server refused it.
  void Function(String entryId)? onDeleteDropped;

  /// Called when a queued restore was dropped because the server refused it.
  /// The deletion stands, so the entry stays in Recently deleted and the owner
  /// hears that their restore could not be applied.
  void Function(String entryId)? onRestoreDropped;

  /// Replays queued pin/tag edits after key uploads, so uploaded entries are
  /// already rebound to their server IDs. Deferred edits stay queued; only
  /// server-proven rejections roll back, with a warning through
  /// [onOrganizationRollback].
  Future<void> _drainOrganization(bool Function() allowed) async {
    try {
      final outbox = runtime.organizationOutbox,
          store = runtime.syncStore,
          snap = runtime.snapshot;
      if (!allowed() || outbox == null || store == null || snap == null) return;
      final pending = outbox.pending();
      if (pending.isEmpty) return;
      if (pending.any(
        (i) =>
            (i.uploadReceipt != null || i.targetCreatedAt != null) &&
            i.incarnation == null,
      )) {
        final mountedStore = _store;
        if (mountedStore != null) await _bootstrap(mountedStore);
      }
      bool current() =>
          allowed() &&
          identical(runtime.organizationOutbox?.database, outbox.database);
      if (!current()) return;
      Future<bool> refresh([
        String? reconciledOperationId,
        bool publishConfirmed = false,
      ]) async {
        if (!current()) return false;
        final reply = await organizationRefresh?.call();
        return current() &&
            reply?.status == 200 &&
            _observeOrganization(
              reply!.body,
              reconciledOperationId: reconciledOperationId,
              publishConfirmed: publishConfirmed,
            );
      }

      final drain = OrganizationDrain(
        outbox: outbox,
        request: (path, body) async {
          if (!current()) return const WorkspaceMetadataReply(409, '{}');
          final reply = await request(path, body);
          return current() ? reply : const WorkspaceMetadataReply(409, '{}');
        },
        scope: () => store.scope,
        owner: () => snap.ownerId,
        owned: _ownedEntryIds,
        incarnations: () => store.incarnations(),
        isCurrent: current,
        refresh: refresh,
        reconcile: refresh,
      );
      final report = await drain.drain();
      // Exact acknowledgements keep the visible after-image until a live GET
      // can install a confirmed baseline. Do not switch to a stale live store
      // just because the last intent disappeared from the queue.
      if (current() && report.rejected.isNotEmpty) {
        onOrganizationRollback?.call(report.rejected.length);
      }
      if (current() && report.acknowledged > 0 && !report.stopped) {
        await refresh(null, true);
      }
    } catch (_) {}
  }

  void _changed() {
    final ready = runtime.syncStore;
    final allowed = _foregroundAuthority();
    if (ready == null || !allowed()) {
      _stop();
      return;
    }
    if (_nudger != null && _store?.scope == ready.scope) {
      if (!_bootstrapHadSnapshot && runtime.snapshot != null) {
        _bootstrapHadSnapshot = true;
        unawaited(_trackWriter(_bootstrap(_store!)));
      }
      return;
    }
    _stop();
    final store = ready;
    _bootstrapHadSnapshot = runtime.snapshot != null;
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
          allowed() &&
          runtime.syncStore?.scope == scope &&
          runtime.phase == NativeOfflineWorkspacePhase.ready,
    );
    _store = store;
    _stopped = false;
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
    unawaited(_trackWriter(_bootstrap(store)));
    nudge();
  }

  /// One bootstrap at a time. An admission and a realtime hint can both ask for
  /// a rebuild at once; running them side by side let an older answer land after
  /// a newer one (app#723 review). A caller that arrives while a read is in
  /// flight shares that read instead of queueing a second one: the next hint,
  /// resume or admission asks again, and queueing made every extra caller another
  /// request against the upload gate in a retired workspace.
  Future<bool> _bootstrap(DurableWorkspaceSyncStore store) {
    final running = _bootstrapRun;
    if (running != null) return running;
    final next = _bootstrapOnce(store);
    _bootstrapRun = next;
    return next.whenComplete(() {
      if (identical(_bootstrapRun, next)) _bootstrapRun = null;
    });
  }

  Future<bool>? _bootstrapRun;

  Future<bool> _bootstrapOnce(DurableWorkspaceSyncStore store) async {
    final allowed = _foregroundAuthority();
    final fetch = bootstrap;
    final outbox = runtime.organizationOutbox;
    if (!allowed() || fetch == null || outbox == null) return false;
    try {
      final reply = await fetch(WorkspaceBootstrap.path);
      // Drop the answer if the workspace changed or locked meanwhile.
      if (!allowed() ||
          !identical(_store, store) ||
          !identical(runtime.organizationOutbox?.database, outbox.database)) {
        return false;
      }
      if (reply.status != 200) return false;
      final owner = runtime.snapshot?.ownerId;
      if (owner == null) return false;
      final parsed = WorkspaceBootstrap.parse(reply.body, viewerId: owner);
      store.applyBootstrap(parsed);
      if (!allowed() ||
          !identical(_store, store) ||
          !identical(runtime.organizationOutbox?.database, outbox.database)) {
        return false;
      }
      outbox.bindVerifiedIntents(
        {for (final e in parsed.owned) e.entryId: e.incarnation},
        {
          for (final e in parsed.owned)
            if (e.createdAt != null) e.entryId: e.createdAt!,
        },
      );
      return true;
    } catch (_) {
      // Offline or refused: the local copy and queue are left as they are.
      return false;
    }
  }

  void _stop() {
    _stopped = true;
    _cancelPendingRetry();
    _retryAttempt = 0;
    _bootstrapHadSnapshot = false;
    final oldNudger = _nudger;
    if (oldNudger != null) unawaited(_trackWriter(oldNudger.stopAndDrain()));
    _nudger = null;
    _store = null;
    _organizationPassRequested = false;
  }

  @visibleForTesting
  bool get running => _nudger != null;

  void dispose() {
    runtime.removeListener(_changed);
    _stop();
  }
}
