import 'dart:async';
import 'dart:convert';

import 'dart:math';

import 'package:flutter/foundation.dart';

import '../session_contract.dart';
import '../local_codes_display.dart';
import 'durable_workspace_edits.dart';
import 'durable_workspace_sync_store.dart';
import 'native_seed_custody.dart';
import 'native_workspace_code_reader.dart';
import 'native_workspace_snapshot.dart';
import 'native_workspace_unlock.dart';
import 'otp_account.dart';
import 'durable_entry_deletes.dart';
import 'durable_organization_outbox.dart';
import 'pending_add_store.dart';
import 'secret_store.dart';

enum NativeOfflineWorkspacePhase { locked, opening, ready, unavailable }

/// Local display lifetime, independent of the server login lifetime. Admission
/// comes from durable native owner/install/epoch state plus local app unlock.
/// Does not restore a session, enroll, provision, sync or grant management.
final class NativeOfflineWorkspaceRuntime extends ChangeNotifier {
  NativeOfflineWorkspaceRuntime({
    required this.clock,
    this.foregroundGeneration,
  });
  final int Function()? foregroundGeneration;

  bool Function() _operationLease(bool Function()? caller) {
    final focus = foregroundGeneration?.call(), mount = _generation;
    return () =>
        !_disposed &&
        _generation == mount &&
        foregroundGeneration?.call() == focus &&
        _unlocked?.call() == true &&
        !_logoutWriterDenied(_session) &&
        (caller?.call() ?? true);
  }

  // Do not race a fresh restore against a native write already in flight
  // before focus was lost. Every queued operation checks its own lease again.
  Future<void>? _custodyWrites;
  final _logoutWriterDenials = <(String, String, int)>{};

  bool _logoutWriterDenied(NativeWorkspaceUnlockSession? session) {
    final db = session?.database;
    return db != null &&
        _logoutWriterDenials.contains((db.owner, db.install, db.epoch));
  }

  /// Fence the exact mounted SQLCipher session before draining the separate
  /// runtime custody chain. File import can write directly through this
  /// runtime without entering NativeWorkspaceSyncMount's pump. A timeout
  /// holds the fence and the writer is still considered open.
  Future<bool> drainConfirmedLogoutCustody({
    required String owner,
    required String install,
    required int epoch,
    required Duration timeout,
  }) async {
    final exact = _session;
    final db = exact?.database;
    if (_disposed ||
        db == null ||
        (db.owner, db.install, db.epoch) != (owner, install, epoch)) {
      return false;
    }
    _logoutWriterDenials.add((owner, install, epoch));
    final tail = _custodyWrites;
    try {
      await tail?.timeout(timeout);
    } on TimeoutException {
      return false;
    }
    return !_disposed && identical(exact, _session) && _custodyWrites == null;
  }

  bool _custodyCleanupPending = false;
  bool get custodyCleanupPending => _custodyCleanupPending;
  Future<T> _serializeCustody<T>(Future<T> Function() work) async {
    final prior = _custodyWrites;
    final done = Completer<void>();
    _custodyWrites = done.future;
    try {
      if (prior != null) await prior;
      return await work();
    } finally {
      if (identical(_custodyWrites, done.future)) _custodyWrites = null;
      done.complete();
    }
  }

  final int Function() clock;
  NativeOfflineWorkspacePhase phase = NativeOfflineWorkspacePhase.locked;
  NativeWorkspaceSnapshot? _snapshot;
  NativeWorkspaceUnlockSession? _session;
  NativeWorkspaceCodeReader? _codes;
  int _generation = 0, _displayProjectionRevision = 0;
  bool _disposed = false;
  bool Function()? _unlocked;
  List<ReceivedCode> _local = const [];
  NativeSeedCustody? _custody;
  int _epoch = 0;
  bool _uploadOnly = false, _settlingRetiredQueue = false;
  bool get uploadOnly => _uploadOnly;

  /// Local presentation and new user edits are separate from replaying the
  /// old outbox. Even before an upload-only reopen, an erased or unconfirmed
  /// epoch must not fall back to its cache or accept fresh work.
  bool get canPresentOrEdit {
    final saved = snapshot;
    return !_uploadOnly &&
        saved != null &&
        !_localDenied(saved.ownerId, saved.epoch);
  }

  bool get _queueBlocked {
    final saved = _snapshot;
    return _logoutWriterDenied(_session) ||
        _settlingRetiredQueue ||
        (saved != null &&
            (_eraseCheckPending(saved.ownerId, saved.epoch) ||
                (!_uploadOnly && _localDenied(saved.ownerId, saved.epoch))));
  }

  final _retiredThrough = <String, int>{};
  final _checkingErase = <String, int>{};
  // Native admission observations are an independent fence. Confirming that
  // admission is current cannot clear an unsettled manual Discard fence.
  ({String owner, int epoch})? _admissionSuspended;

  void suspendNativeAdmission(String owner, int epoch, bool suspended) {
    final old = _admissionSuspended;
    if (suspended) {
      if (old?.owner == owner && old?.epoch == epoch) return;
      _admissionSuspended = (owner: owner, epoch: epoch);
    } else {
      if (old?.owner != owner || old?.epoch != epoch) return;
      _admissionSuspended = null;
    }
    notifyListeners();
  }

  /// The device key is gone, so stored copies can never be read again. The
  /// listener deletes them (settled #526 behavior). Only [CustodyError
  /// .missingKey] reaches here — locked, unavailable or tampered stores never
  /// do, so a transient or unproven state can never trigger deletion.
  void Function(String owner)? onKeyLoss;

  void _reportKeyLoss(String owner) {
    final callback = onKeyLoss;
    if (callback == null) return;
    try {
      callback(owner);
    } catch (_) {}
  }

  /// A presentation fence only. Do not treat an in-flight or unreadable
  /// opt-out as a confirmed retirement, and do not suspend newer epochs.
  void setEraseCheck(String owner, int? through) {
    if (_disposed || _checkingErase[owner] == through) return;
    if (through == null) {
      _checkingErase.remove(owner);
    } else {
      _checkingErase[owner] = through;
    }
    notifyListeners();
  }

  bool _localDenied(String owner, int epoch) =>
      _logoutWriterDenied(_session) ||
      epoch <= (_retiredThrough[owner] ?? -1) ||
      _eraseCheckPending(owner, epoch) ||
      (_admissionSuspended?.owner == owner &&
          _admissionSuspended?.epoch == epoch);

  bool _eraseCheckPending(String owner, int epoch) =>
      epoch <= (_checkingErase[owner] ?? -1);

  bool isLocalEpochRetired(String owner, int epoch) =>
      epoch <= (_retiredThrough[owner] ?? -1);

  void retireLocalCodesThrough(String owner, int epoch) {
    if (_disposed || epoch <= (_retiredThrough[owner] ?? -1)) return;
    _retiredThrough[owner] = epoch;
    if (_snapshot?.ownerId == owner && _epoch <= epoch) {
      _codes?.close();
      _codes = null;
      _local = const [];
    }
    notifyListeners();
  }

  NativeWorkspaceSnapshot? get snapshot {
    if (phase != NativeOfflineWorkspacePhase.ready ||
        _unlocked?.call() != true) {
      return null;
    }
    final saved = _snapshot;
    if (saved == null) return null;
    final hidden = _hiddenByDelete;
    if (hidden.isEmpty || !saved.entries.any((e) => hidden.contains(e.id))) {
      return saved;
    }
    // A queued deletion hides its entry and codes at presentation. The stored
    // snapshot keeps them, so dropping the record brings the entry back without
    // a rebuild or a server round trip.
    return NativeWorkspaceSnapshot(
      ownerId: saved.ownerId,
      installId: saved.installId,
      epoch: saved.epoch,
      savedAtMs: saved.savedAtMs,
      entries: saved.entries.where((e) => !hidden.contains(e.id)),
      codes: saved.codes.where((c) => !hidden.contains(c.entryId)),
      sources: saved.sources,
      unassigned: saved.unassigned,
    );
  }

  Set<String>? _hiddenEntries;

  /// Recomputes the entries hidden by a queued deletion. Call after a record is
  /// written, confirmed or dropped.
  void invalidateDeleteProjection() {
    _hiddenEntries = null;
    notifyListeners();
  }

  Set<String> get _hiddenByDelete {
    final cached = _hiddenEntries;
    if (cached != null) return cached;
    Set<String> hidden;
    try {
      // A record whose restore was requested no longer hides its entry: the
      // owner asked for it back, and the record stays only so the drain can
      // resolve a delete that may already have been sent.
      hidden = {
        for (final record
            in entryDeletes?.pending() ?? const <PendingEntryDelete>[])
          if (!record.restoreRequested) record.entryId,
      };
    } catch (_) {
      hidden = const <String>{};
    }
    return _hiddenEntries = hidden;
  }

  // This exposes no rows and does not authorize a database or custody read.
  // A native host can use it to retain an already verified display.
  bool holdsPresentationScope(String owner, String install, int epoch) {
    final saved = _snapshot;
    return !_disposed &&
        !_uploadOnly &&
        phase == NativeOfflineWorkspacePhase.ready &&
        saved?.ownerId == owner &&
        saved?.installId == install &&
        saved?.epoch == epoch &&
        !_localDenied(owner, epoch);
  }

  /// The durable queue of offline metadata edits, only while the workspace is
  /// open and the app is unlocked. A new wrapper each call; state lives in the
  /// encrypted database.
  DurableWorkspaceSyncStore? get syncStore {
    final session = _session;
    if (session == null ||
        _queueBlocked ||
        phase != NativeOfflineWorkspacePhase.ready ||
        _unlocked?.call() != true) {
      return null;
    }
    return DurableWorkspaceSyncStore(DurableWorkspaceEdits(session.database));
  }

  /// The OFF queue choice "Discard": forget every offline change that never
  /// reached the server, across the edit journal, pending key adds and the
  /// organization outbox, in one transaction. Server-confirmed state stays;
  /// the organization projection returns to its confirmed baseline now, and
  /// the visible snapshot reconciles against the next authenticated read.
  /// False when the workspace is unavailable: nothing is dropped then.
  Future<bool> discardPendingLocalWork(String owner) async {
    final session = _session, saved = snapshot;
    if (_disposed ||
        session == null ||
        _logoutWriterDenied(session) ||
        saved == null ||
        saved.ownerId != owner ||
        phase != NativeOfflineWorkspacePhase.ready ||
        _unlocked?.call() != true) {
      return false;
    }
    final database = session.database;
    final store = PendingAddStore(database);
    final localIds = {for (final p in store.list()) p.localId};
    // Locally added, never-confirmed entries leave the visible list with
    // their queue records; their seeds are erased by the same OFF.
    final next = NativeWorkspaceSnapshot(
      ownerId: saved.ownerId,
      installId: saved.installId,
      epoch: saved.epoch,
      savedAtMs: saved.savedAtMs,
      entries: [
        for (final e in saved.entries)
          if (!localIds.contains(e.id)) e,
      ],
      codes: saved.codes,
      sources: saved.sources,
      unassigned: saved.unassigned,
    );
    database.transaction(() {
      DurableWorkspaceEdits(database).dropPendingInTransaction();
      store.dropAllInTransaction();
      database.put('snapshot', 'ui', next.toJson());
      DurableOrganizationOutbox(database).dropAllInTransaction(
        owned: {
          for (final e in next.entries)
            if (e.manage) e.id,
        },
        incarnations: DurableWorkspaceSyncStore(DurableWorkspaceEdits(database))
            .incarnations(),
      );
    });
    if (_disposed || _session != session) return false;
    _adoptProjection(next);
    await refreshLocalCodes();
    notifyListeners();
    return true;
  }

  /// The durable offline organization outbox for this workspace: queued
  /// pins/tags and the optimistic projection. Null when unavailable.
  DurableOrganizationOutbox? get organizationOutbox {
    final session = _session;
    if (session == null ||
        _queueBlocked ||
        phase != NativeOfflineWorkspacePhase.ready ||
        _unlocked?.call() != true) {
      return null;
    }
    return DurableOrganizationOutbox(session.database);
  }

  /// Entries a queued deletion is hiding, with the label to show and the moment
  /// the deletion was queued. Read from the stored snapshot, not the projection:
  /// the projection is what hides them (app#715).
  List<({String id, String label, int queuedAtMs})> queuedDeletedEntries() {
    final saved = _snapshot;
    if (saved == null) return const [];
    final Set<String> hidden;
    try {
      hidden = _hiddenByDelete;
    } catch (_) {
      return const [];
    }
    if (hidden.isEmpty) return const [];
    final out = <({String id, String label, int queuedAtMs})>[];
    Map<String, int> queuedAt;
    try {
      queuedAt = {
        for (final record
            in entryDeletes?.pending() ?? const <PendingEntryDelete>[])
          record.entryId: record.stamp.editedAtMs,
      };
    } catch (_) {
      return const [];
    }
    for (final entry in saved.entries) {
      if (!hidden.contains(entry.id)) continue;
      out.add((
        id: entry.id,
        // What the entry is called: its service, or the account when the
        // service says nothing. Same label the list shows for a live entry.
        label: entry.service.trim().isEmpty ? entry.account : entry.service,
        queuedAtMs: queuedAt[entry.id] ?? saved.savedAtMs,
      ));
    }
    return out;
  }

  /// Deletions queued while offline for this workspace, or null when
  /// unavailable. Same durability gate as the organization outbox.
  DurableEntryDeletes? get entryDeletes {
    final session = _session;
    if (session == null ||
        _queueBlocked ||
        phase != NativeOfflineWorkspacePhase.ready ||
        _unlocked?.call() != true) {
      return null;
    }
    return DurableEntryDeletes(session.database);
  }

  /// Pins and tags last saved for owned entries, or null when unavailable.
  Map<String, Object?>? get organization {
    try {
      return syncStore?.organization();
    } catch (_) {
      return null;
    }
  }

  /// Offline changes still waiting to reach the server. Zero when locked.
  ///
  /// Lenient on purpose: this is what the UI shows and what the sign-out
  /// warning counts, where a thrown read would be worse than a count. The sync
  /// pass uses [pendingChangeCountStrict], because there an unreadable queue
  /// must not read as an empty one.
  int get pendingChangeCount {
    try {
      return pendingChangeCountStrict;
    } catch (_) {
      return 0;
    }
  }

  /// The same count, but an unreadable edit journal or organization outbox
  /// throws instead of reading as zero. Answering zero made the sync pass
  /// decide there was nothing to do and stop retrying without a word (app#719);
  /// the pass surfaces the failure instead and keeps retrying.
  int get pendingChangeCountStrict {
    final store = syncStore;
    if (store == null) return 0;
    return store.pending().length +
        (pendingAdds?.count() ?? 0) +
        (organizationOutbox?.database.organizationIntentCount() ?? 0);
  }

  /// Read only the currently open, exact workspace. A miss, unavailable
  /// queue or read error is not proof that the queue is empty.
  int? pendingChangeCountForScope(String owner, String install, int epoch) {
    try {
      final db = _session?.database;
      if (db == null ||
          (db.owner, db.install, db.epoch) != (owner, install, epoch)) {
        return null;
      }
      // This is a live-workspace read, not a count of a retired replay queue.
      // The database identity alone cannot prove live admission, even when
      // it is ready but has no UI snapshot yet.
      if (_uploadOnly || _localDenied(owner, epoch)) return null;
      final edits = syncStore;
      final adds = pendingAdds;
      final organization = organizationOutbox;
      if (edits == null || adds == null || organization == null) return null;
      return edits.pending().length +
          adds.count() +
          organization.database.organizationIntentCount();
    } catch (_) {
      return null;
    }
  }

  /// Keys added offline that the server has not confirmed yet.
  PendingAddStore? get pendingAdds {
    final session = _session;
    if (session == null ||
        _queueBlocked ||
        phase != NativeOfflineWorkspacePhase.ready ||
        _unlocked?.call() != true) {
      return null;
    }
    return PendingAddStore(session.database);
  }

  /// Ids of entries that exist only on this device so far.
  Set<String> get pendingAddIds {
    try {
      return {
        for (final p in pendingAdds?.list() ?? const <PendingAdd>[]) p.localId,
      };
    } catch (_) {
      return const {};
    }
  }

  static String _token(Random r, int bytes) {
    const a =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    return [for (var i = 0; i < bytes; i++) a[r.nextInt(64)]].join();
  }

  /// Adds keys while the server cannot be reached. Order matters for crashes:
  /// the encrypted pending record and the list entry are saved first in one
  /// transaction, then the key goes into native custody so its code works. If
  /// custody refuses, everything is rolled back. If the app dies between the
  /// two, [restorePendingCustody] puts the key into custody from the pending
  /// record. Returns false when nothing was kept.
  Future<bool> addKeysOffline(
    List<OtpAccount> accounts, {
    Random? random,
    List<String?>? catalogIds,
    bool Function()? isCurrent,
    void Function(List<String>)? onStaged,
  }) {
    final lease = _operationLease(isCurrent);
    if (!lease()) return Future<bool>.value(false);
    final session = _session, saved = snapshot, custody = _custody;
    final store = pendingAdds;
    return _serializeCustody(() async {
      bool current() =>
          lease() &&
          identical(_session, session) &&
          identical(_custody, custody) &&
          saved != null &&
          !_localDenied(saved.ownerId, saved.epoch);
      if (!current() ||
          session == null ||
          saved == null ||
          custody == null ||
          store == null ||
          accounts.isEmpty ||
          accounts.length > 200) {
        return false;
      }
      final r = random ?? Random.secure();
      final nonce = 'v2:${_token(r, 32)}', admission = _token(r, 32);
      final now = clock();
      final batch = [
        for (var i = 0; i < accounts.length; i++)
          PendingAdd.fromAccount(
            accounts[i],
            catalogId: catalogIds != null && i < catalogIds.length
                ? catalogIds[i]
                : null,
            localId: 'local-${_token(r, 24)}',
            batchNonce: nonce,
            admissionId: admission,
            createdAtMs: now,
          ),
      ];
      final latest = snapshot!;
      final next = _withEntries(latest, [for (final p in batch) p.toEntry()]);
      try {
        store.addBatch(
          batch,
          alsoInTransaction: () =>
              session.database.put('snapshot', 'ui', next.toJson()),
        );
      } catch (_) {
        return false;
      }
      final ids = [for (final p in batch) p.localId];
      onStaged?.call(List.unmodifiable(ids));
      final done = <PendingAdd>[];
      try {
        for (final p in batch) {
          if (!current()) return true;
          await _provision(custody, saved.ownerId, saved.epoch, p);
          done.add(p);
        }
      } catch (_) {
        for (final p in done) {
          if (!current()) return true;
          try {
            await custody.delete(saved.ownerId, p.localId, seedVersion: 1);
          } catch (_) {}
        }
        if (!current()) return true;
        try {
          store.remove(
            [for (final p in batch) p.localId],
            alsoInTransaction: () =>
                session.database.put('snapshot', 'ui', latest.toJson()),
          );
        } catch (_) {}
        return false;
      }
      if (!current()) return true;
      _adoptProjection(_keepPending(snapshot!));
      await refreshLocalCodes(isCurrent: current);
      return true;
    });
  }

  Future<void> _provision(
    NativeSeedCustody custody,
    String owner,
    int epoch,
    PendingAdd p,
  ) async {
    final seed = p.secretBytes();
    try {
      await custody.provision(
        ownerId: owner,
        entryId: p.localId,
        seedVersion: 1,
        algorithm: p.algorithm,
        digits: p.digits,
        period: p.period,
        seed: seed,
        epoch: epoch,
      );
    } finally {
      seed.fillRange(0, seed.length, 0);
    }
  }

  bool _uploading = false;

  /// Sends keys added offline to the server, one batch at a time, once the
  /// server can be reached. The batch is marked "sent" on disk before it leaves,
  /// and a sent batch is only ever retried with the same nonce and the same
  /// items, so the server recognises it and never saves a key twice. Returns
  /// how many keys the server confirmed and this device cleaned up.
  Future<int> uploadPendingAdds(
    Future<({int status, Map<String, dynamic>? body})> Function(
      String path,
      Map<String, dynamic> body,
    )
    post, {
    bool Function()? isCurrent,
  }) async {
    final permitted = _operationLease(isCurrent);
    if (_uploading || !permitted()) return 0;
    _uploading = true;
    var confirmed = 0;
    try {
      while (true) {
        final session = _session, store = pendingAdds;
        if (session == null ||
            store == null ||
            snapshot == null ||
            !permitted()) {
          return confirmed;
        }
        final all = store.list();
        if (all.isEmpty) return confirmed;
        final nonce = all.first.batchNonce;
        final batch = [
          for (final p in all)
            if (p.batchNonce == nonce) p,
        ];
        if (batch.any((p) => p.admissionId != batch.first.admissionId)) {
          return confirmed;
        }
        if (!batch.every((p) => p.sent)) store.markSent(nonce);
        final ({int status, Map<String, dynamic>? body}) reply;
        try {
          reply = await post('/v1/manage/totp/batch-begin', {
            'protocol': 3,
            'admissionId': batch.first.admissionId,
            'batchNonce': nonce,
            'items': [for (final p in batch) p.toUploadItem()],
          });
        } catch (_) {
          return confirmed; // Outcome unknown: same nonce next time.
        }
        if (!permitted() || _session != session) return confirmed;
        final ids = reply.body?['entryIds'];
        final saved =
            (reply.status == 200 || reply.status == 201) &&
            reply.body?['status'] == 'saved' &&
            reply.body?['protocol'] == 3 &&
            reply.body?['admissionId'] == batch.first.admissionId &&
            ids is List &&
            ids.length == batch.length &&
            ids.every((x) => x is String && x.isNotEmpty) &&
            ids.toSet().length == ids.length;
        // Not confirmed: kept on this device and retried later.
        if (!saved) {
          return confirmed;
        }
        final completed = await _serializeCustody(() async {
          if (!permitted() || _session != session || pendingAdds == null) {
            return false;
          }
          await _finishUpload(batch, {
            for (var i = 0; i < batch.length; i++)
              batch[i].localId: ids[i] as String,
          }, isCurrent: permitted);
          return true;
        });
        if (!completed) return confirmed;
        confirmed += batch.length;
      }
    } finally {
      _uploading = false;
    }
  }

  /// The server has the batch. Drop the queue copies and the local list
  /// entries and rebind queued organization intents from the local IDs to the
  /// server-confirmed IDs, all in one transaction, then the local custody
  /// entries. The server's own entries arrive through the normal sync. If the
  /// app dies in between, a leftover custody entry is not in the list (so
  /// shows nothing) and is removed on the next open; the nonce-stable retry
  /// returns the same server IDs, so the mapping is re-derived.
  Future<void> _finishUpload(
    List<PendingAdd> batch,
    Map<String, String> localToActual, {
    required bool Function() isCurrent,
  }) async {
    final session = _session, store = pendingAdds, saved = _snapshot;
    final custody = _custody;
    if (session == null || store == null || saved == null) return;
    final ids = {for (final p in batch) p.localId};
    final next = NativeWorkspaceSnapshot(
      ownerId: saved.ownerId,
      installId: saved.installId,
      epoch: saved.epoch,
      savedAtMs: saved.savedAtMs,
      entries: [
        for (final e in saved.entries)
          if (!ids.contains(e.id)) e,
      ],
      codes: saved.codes,
      sources: saved.sources,
      unassigned: saved.unassigned,
    );
    store.remove(
      ids,
      alsoInTransaction: () {
        session.database.put('snapshot', 'ui', next.toJson());
        DurableOrganizationOutbox(session.database).rebindEntries(
          localToActual,
          uploadReceipt: (
            admission: batch.first.admissionId,
            nonce: batch.first.batchNonce,
          ),
        );
      },
    );
    _adoptProjection(next);
    if (custody != null) {
      for (final id in ids) {
        if (!isCurrent() || _session != session || snapshot == null) {
          if (_session == session) _custodyCleanupPending = true;
          return;
        }
        try {
          await custody.delete(saved.ownerId, id, seedVersion: 1);
        } catch (_) {
          if (_session == session) _custodyCleanupPending = true;
        }
      }
    }
    if (!isCurrent() || _session != session || snapshot == null) return;
    await refreshLocalCodes(isCurrent: isCurrent);
  }

  /// After a crash between saving a pending add and putting its key into
  /// custody, the key is provisioned again from the pending record. A key that
  /// is already in custody is left alone.
  Future<void> restorePendingCustody({bool Function()? isCurrent}) {
    final lease = _operationLease(isCurrent);
    if (!lease()) return Future<void>.value();
    final session = _session,
        custody = _custody,
        store = pendingAdds,
        saved = snapshot;
    return _serializeCustody(() async {
      bool current() =>
          lease() &&
          identical(_session, session) &&
          identical(_custody, custody) &&
          saved != null &&
          !_localDenied(saved.ownerId, saved.epoch);
      if (custody == null || store == null || saved == null || !current()) {
        return;
      }
      try {
        final catalog = await custody.readCatalog(saved.ownerId);
        if (!current()) return;
        final have = {for (final e in catalog.entries) e.entryId};
        final pending = store.list();
        final uploadOnly = store.database.rolloverUploadOnly();
        for (final p in pending) {
          if (!current()) return;
          if (!have.contains(p.localId) && !uploadOnly.contains(p.localId)) {
            await _provision(custody, saved.ownerId, saved.epoch, p);
          }
        }
        // Left over from a crash after the server confirmed a key.
        final keep = {for (final p in pending) p.localId};
        for (final id in have) {
          if (!current()) return;
          if (id.startsWith('local-') && !keep.contains(id)) {
            await custody.delete(saved.ownerId, id, seedVersion: 1);
          }
        }
        if (!current()) return;
        _custodyCleanupPending = false;
        final activeSnapshot = snapshot!;
        final restored = _keepPending(activeSnapshot);
        if (!identical(restored, activeSnapshot)) _adoptProjection(restored);
        await refreshLocalCodes(isCurrent: current);
      } catch (_) {}
    });
  }

  /// A fresh server snapshot must not drop keys that only exist here yet.
  NativeWorkspaceSnapshot _keepPending(NativeWorkspaceSnapshot incoming) {
    try {
      final store = pendingAdds;
      final pending = store?.list() ?? const <PendingAdd>[];
      final frozen = store?.database.rolloverUploadOnly() ?? const <String>{};
      final have = {for (final e in incoming.entries) e.id};
      final extra = [
        for (final p in pending)
          if (!have.contains(p.localId) && !frozen.contains(p.localId))
            p.toEntry(),
      ];
      return extra.isEmpty ? incoming : _withEntries(incoming, extra);
    } catch (_) {
      return incoming;
    }
  }

  static NativeWorkspaceSnapshot _withEntries(
    NativeWorkspaceSnapshot s,
    List<ManagedEntry> extra,
  ) => NativeWorkspaceSnapshot(
    ownerId: s.ownerId,
    installId: s.installId,
    epoch: s.epoch,
    savedAtMs: s.savedAtMs,
    entries: [...s.entries, ...extra],
    codes: s.codes,
    sources: s.sources,
    unassigned: s.unassigned,
  );

  List<ReceivedCode> get visibleCodes {
    final saved = snapshot;
    if (saved == null) return const [];
    final totp = saved.entries
        .where((e) => e.totp && e.manage)
        .map((e) => e.id)
        .toSet();
    final current = {
      for (final c in saved.activeCodes(clock()))
        if (!totp.contains(c.entryId)) c.entryId: c,
    };
    for (final code in _local) {
      if (!_localDenied(saved.ownerId, saved.epoch) && code.active(clock())) {
        current[code.entryId] = code;
      }
    }
    return List.unmodifiable(current.values);
  }

  Future<void> open({
    required SecretStore keys,
    required NativeSeedCustody custody,
    required String namespace,
    required String path,
    required String owner,
    required String install,
    required int epoch,
    required bool admittedFreshWorkspace,
    required bool Function() stillLocallyUnlocked,
    bool uploadOnly = false,
    bool discardRetired = false,
  }) async {
    if (_logoutWriterDenials.contains((owner, install, epoch))) return;
    lock();
    if (_disposed) return;
    final generation = _generation;
    _unlocked = stillLocallyUnlocked;
    if (discardRetired && !uploadOnly || uploadOnly && admittedFreshWorkspace) {
      throw ArgumentError(
        'A retired scope opens existing storage for cleanup only',
      );
    }
    _uploadOnly = uploadOnly;
    _settlingRetiredQueue = discardRetired;
    _custody = uploadOnly ? null : custody;
    _epoch = epoch;
    bool active() =>
        !_disposed && generation == _generation && stillLocallyUnlocked();
    phase = NativeOfflineWorkspacePhase.opening;
    notifyListeners();
    NativeWorkspaceUnlockSession? opened;
    try {
      opened = await NativeWorkspaceUnlockSession.open(
        keys: keys,
        namespace: namespace,
        path: path,
        owner: owner,
        install: install,
        epoch: epoch,
        admittedFreshWorkspace: admittedFreshWorkspace,
        stillUnlocked: active,
      );
      final saved = opened.cache.read();
      if (!active()) {
        opened.close();
        return;
      }
      _session = opened;
      _snapshot = saved;
      _hiddenEntries = null;
      if (uploadOnly) {
        // Retired storage exists only to settle previous queue work. Avoid
        // creating code readers or provisioning from pending additions.
        phase = NativeOfflineWorkspacePhase.ready;
        if (discardRetired && !await discardPendingLocalWork(owner)) {
          throw StateError('Retired queue cleanup incomplete');
        }
        if (!active()) return;
        _settlingRetiredQueue = false;
        notifyListeners();
        return;
      }
      _codes = NativeWorkspaceCodeReader(
        custody: custody,
        owner: owner,
        epoch: epoch,
        stillUnlocked: active,
        clock: clock,
      );
      phase = NativeOfflineWorkspacePhase.ready;
      notifyListeners();
      await restorePendingCustody();
      await refreshLocalCodes();
    } catch (_) {
      opened?.close();
      if (active()) {
        _session = null;
        _snapshot = null;
        _local = const [];
        phase = NativeOfflineWorkspacePhase.unavailable;
        notifyListeners();
      }
    }
  }

  /// Codes for [ids] in the same document the server sends for a batch, made
  /// from the keys stored on this device. Only entries whose key is stored,
  /// unlocked and current are included; the rest are listed as unavailable.
  /// Null when nothing can be made here (locked, no custody, no stored key),
  /// so the caller asks the server as before.
  Future<String?> localBatchBody(
    List<String> ids, {
    required int windowSeconds,
    required int fromSeconds,
    int minPeriodSeconds = 20,
  }) async => (await localBatch(
    ids,
    windowSeconds: windowSeconds,
    fromSeconds: fromSeconds,
    minPeriodSeconds: minPeriodSeconds,
  ))?.body;

  Future<LocalTotpBatchResponse?> localBatch(
    List<String> ids, {
    required int windowSeconds,
    required int fromSeconds,
    int minPeriodSeconds = 20,
  }) async {
    final custody = _custody, saved = snapshot, generation = _generation;
    if (custody == null || saved == null || _unlocked?.call() != true) {
      return null;
    }
    final epoch = saved.epoch, owner = saved.ownerId;
    bool retired() => epoch <= (_retiredThrough[owner] ?? -1);
    bool suspended() => _eraseCheckPending(owner, epoch);
    bool alive() =>
        !_disposed &&
        generation == _generation &&
        _unlocked?.call() == true &&
        !retired() &&
        !suspended();
    try {
      final nowMs = clock();
      if (nowMs < 0) return null;
      final reference = nowMs + fromSeconds * 1000;
      final horizon =
          reference + (windowSeconds < 60 ? windowSeconds : 60) * 1000;
      final catalog = await custody.readCatalog(saved.ownerId);
      if (!alive() || !catalog.enabled || catalog.epoch != _epoch) return null;
      final byId = {for (final e in catalog.entries) e.entryId: e};
      final entries = <Map<String, Object?>>[];
      final omitted = <Map<String, Object?>>[];
      var total = 0;
      // Plan every entry's timestamps first, then generate them all in one
      // store round trip: per-code channel calls made a cold workspace open
      // take about a second for a full page of entries.
      final planned = <(String, CustodyCatalogEntry, int, List<int>)>[];
      for (final id in ids) {
        final e = byId[id];
        final usable =
            e != null &&
            e.epoch == _epoch &&
            e.seedVersion >= e.floor &&
            e.seedVersion >= e.minAcceptedVersion &&
            e.period >= 1 &&
            e.period <= 86400 &&
            e.digits >= 6 &&
            e.digits <= 10 &&
            !catalog.pendingPurge.contains(id);
        if (!usable) {
          omitted.add({'entryId': id, 'reason': 'unavailable'});
          continue;
        }
        if (e.period < minPeriodSeconds) {
          omitted.add({'entryId': id, 'reason': 'period_too_short'});
          continue;
        }
        final start = (reference ~/ (e.period * 1000)) * e.period;
        planned.add((
          id,
          e,
          start,
          [for (var t = start; t * 1000 < horizon; t += e.period) t],
        ));
      }
      final requests = [
        for (final (id, e, _, times) in planned)
          for (final t in times)
            BatchCodeRequest(
              entryId: id,
              seedVersion: e.seedVersion,
              unixSeconds: t,
            ),
      ];
      final generated = requests.isEmpty
          ? const <BatchCodeResult>[]
          : await custody.generateBatch(saved.ownerId, requests);
      if (!alive()) return null;
      // Custody may change while generation is in flight. Match each returned
      // row to the current catalog before exposing its digits, as the local
      // current-code reader does. Unchanged rows keep their normal coverage.
      final currentCatalog = await custody.readCatalog(owner);
      if (!alive() ||
          !currentCatalog.enabled ||
          currentCatalog.epoch != epoch) {
        return null;
      }
      final currentById = {
        for (final e in currentCatalog.entries) e.entryId: e,
      };
      final pending = currentCatalog.pendingPurge.toSet();
      var at = 0;
      for (final (id, e, start, times) in planned) {
        final items = generated.sublist(at, at + times.length);
        at += times.length;
        final current = currentById[id];
        if (current == null ||
            pending.contains(id) ||
            current.epoch != epoch ||
            current.seedVersion != e.seedVersion ||
            current.seedVersion < current.floor ||
            current.seedVersion < current.minAcceptedVersion ||
            current.algorithm != e.algorithm ||
            current.digits != e.digits ||
            current.period != e.period ||
            items.any((item) => item.value == null)) {
          omitted.add({'entryId': id, 'reason': 'unavailable'});
          continue;
        }
        total += items.length;
        entries.add({
          'entryId': id,
          'period': e.period,
          'digits': e.digits,
          'validFrom': start,
          'codes': [for (final item in items) item.value!],
        });
      }
      if (entries.isEmpty) return null;
      // One shared horizon: the end of the last code any entry reached.
      var coverage = horizon;
      for (final e in entries) {
        final end =
            ((e['validFrom'] as int) +
                (e['codes'] as List).length * (e['period'] as int)) *
            1000;
        if (end < coverage) coverage = end;
      }
      if (coverage - reference < 1) return null;
      return LocalTotpBatchResponse(
        jsonEncode({
          'serverNow': nowMs,
          'coverageUntil': coverage,
          'totalCodes': total,
          'entries': entries,
          'omitted': omitted,
        }),
        retired,
        suspended: suspended,
      );
    } catch (_) {
      return null;
    }
  }

  /// Presentation only: every managed authenticator entry was generated by
  /// the normal local reader for this mounted workspace. A catalog row, an
  /// enrollment or a server session flag alone is never enough, so the
  /// "Works offline" tag cannot appear before a code actually exists here.
  /// It never generates a code or returns any code material.
  bool hasGeneratedOfflineCodes(String owner) {
    final saved = snapshot;
    if (saved == null || saved.ownerId != owner || !canPresentOrEdit) {
      return false;
    }
    final required = _displayPolicy(saved);
    final generated = _local.map((code) => code.entryId).toSet();
    return required.isNotEmpty && required.keys.every(generated.contains);
  }

  /// Checks catalog eligibility for the Codes notice, not actual key use.
  /// It never generates a code or probes Android Keystore. No managed TOTP
  /// entries means there is nothing to prepare on this device.
  Future<bool> hasUsableSeeds(String owner) async =>
      await catalogOfflineReadiness(owner) == true;

  /// Null means no conclusive result for the mounted scope. Never describe
  /// reopen, lock, an unreadable vault, or a superseded catalog as not ready.
  Future<bool?> catalogOfflineReadiness(String owner) async {
    final saved = snapshot, custody = _custody, generation = _generation;
    if (saved == null || custody == null || owner != saved.ownerId) {
      return null;
    }
    bool current() =>
        !_disposed &&
        generation == _generation &&
        identical(snapshot, saved) &&
        identical(_custody, custody) &&
        !_localDenied(owner, saved.epoch);
    if (!current()) return null;
    final wanted = {
      for (final e in saved.entries)
        if (e.manage && e.totp) e.id: e.expectedDigits,
    };
    if (wanted.isEmpty) return true;
    try {
      final catalog = await custody.readCatalog(owner);
      if (!current() || catalog.epoch != saved.epoch) return null;
      if (!catalog.enabled) return false;
      final usable = {
        for (final entry in catalog.entries)
          if (entry.epoch == saved.epoch &&
              entry.seedVersion >= entry.floor &&
              entry.seedVersion >= entry.minAcceptedVersion &&
              entry.period >= 1 &&
              entry.period <= 86400 &&
              entry.digits >= 6 &&
              entry.digits <= 10 &&
              (wanted[entry.entryId] == null ||
                  wanted[entry.entryId] == entry.digits) &&
              !catalog.pendingPurge.contains(entry.entryId))
            entry.entryId,
      };
      return wanted.keys.every(usable.contains);
    } on CustodyException catch (e) {
      if (e.error == CustodyError.missingKey) _reportKeyLoss(owner);
      return null;
    } catch (_) {
      return null;
    }
  }

  /// The expiry display uses a fresh, single-period read, never a saved code
  /// or the mixed local/server batch route. Its result cannot outlive the
  /// mounted entry policy or unlock lifetime that authorized the read.
  Future<LocalDisplayResult?> readLocalDisplay(
    String owner, {
    Map<String, int>? periodStarts,
    bool Function()? isCurrent,
  }) => _readLocalDisplay(
    owner,
    periodStarts: periodStarts,
    isCurrent: isCurrent,
  );

  Future<LocalDisplayResult?> readColdRenewalDisplay(
    String owner, {
    required ColdRenewalCodeSource source,
    required bool Function() isCurrent,
  }) => _readLocalDisplay(owner, coldSource: source, isCurrent: isCurrent);

  Future<LocalDisplayResult?> _readLocalDisplay(
    String owner, {
    Map<String, int>? periodStarts,
    bool Function()? isCurrent,
    ColdRenewalCodeSource? coldSource,
  }) async {
    final lease = _operationLease(isCurrent);
    final saved = snapshot, custody = _custody, generation = _generation;
    final projectionRevision = _displayProjectionRevision;
    if (saved == null || custody == null || owner != saved.ownerId) return null;
    bool present() =>
        !_disposed &&
        generation == _generation &&
        _displayProjectionRevision == projectionRevision &&
        holdsPresentationScope(owner, saved.installId, saved.epoch) &&
        identical(_custody, custody);
    bool current() => present() && snapshot != null;
    bool readCurrent() => current() && lease();
    if (!readCurrent()) return null;
    final reader = coldSource == null
        ? NativeWorkspaceCodeReader(
            custody: custody,
            owner: owner,
            epoch: saved.epoch,
            stillUnlocked: readCurrent,
            clock: clock,
          )
        : NativeWorkspaceCodeReader.coldRenewal(
            coldSource,
            owner: owner,
            epoch: saved.epoch,
            stillUnlocked: readCurrent,
            clock: clock,
          );
    try {
      final entries = saved.entries.where((e) => e.manage && e.totp);
      final read = await reader.readWithRouting(
        entries,
        periodStarts: periodStarts,
      );
      if (!readCurrent()) return null;
      return (
        codes: _eligibleLocalCodes(saved, read.codes),
        invalidated: read.invalidated,
        current: current,
        present: present,
      );
    } on CustodyException catch (e) {
      // A speculative failure cannot author retirement on this side either.
      // Normal display and post-tap reads still report authoritative loss.
      if (coldSource == null &&
          e.error == CustodyError.missingKey &&
          readCurrent()) {
        _reportKeyLoss(owner);
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      reader.close();
    }
  }

  Future<void> refreshLocalCodes({bool Function()? isCurrent}) async {
    final lease = _operationLease(isCurrent);
    final reader = _codes, saved = snapshot, generation = _generation;
    if (!lease() ||
        reader == null ||
        saved == null ||
        _localDenied(saved.ownerId, saved.epoch)) {
      return;
    }
    try {
      final codes = await reader.read(
        saved.entries.where((e) => e.manage),
        isCurrent: lease,
      );
      if (_disposed ||
          !lease() ||
          generation != _generation ||
          snapshot != saved ||
          _localDenied(saved.ownerId, saved.epoch)) {
        return;
      }
      _local = _eligibleLocalCodes(saved, codes);
    } on CustodyException catch (e) {
      if (!lease() || _disposed || generation != _generation) return;
      if (e.error == CustodyError.missingKey) _reportKeyLoss(saved.ownerId);
      _local = const [];
    } catch (_) {
      if (!lease() || _disposed || generation != _generation) return;
      _local = const [];
    }
    notifyListeners();
  }

  /// Only fresh authenticated data can update the cache. Caller supplies the
  /// admitted owner/install/epoch scope; cache validates all three again.
  void publishAuthenticated(NativeWorkspaceSnapshot saved) {
    final session = _session;
    if (_disposed ||
        session == null ||
        _logoutWriterDenied(session) ||
        phase != NativeOfflineWorkspacePhase.ready ||
        _unlocked?.call() != true) {
      throw StateError('Local workspace unavailable');
    }
    final kept = _keepPending(saved);
    session.cache.save(kept);
    _setDisplayProjection(kept);
    _local = const [];
    notifyListeners();
  }

  Map<String, double>? readCodesFrequency(String owner) {
    if (!canPresentOrEdit || snapshot?.ownerId != owner) return null;
    try {
      return _session?.cache.readCodesFrequency();
    } catch (_) {
      return null;
    }
  }

  bool saveCodesFrequency(String owner, Map<String, double> scores) {
    final saved = snapshot, cache = _session?.cache;
    if (!canPresentOrEdit ||
        saved == null ||
        saved.ownerId != owner ||
        cache == null) {
      return false;
    }
    try {
      // Store only scores for entries in this authenticated UI snapshot.
      cache.saveCodesFrequency({
        for (final entry in saved.entries)
          if (scores.containsKey(entry.id)) entry.id: scores[entry.id]!,
      });
      return true;
    } catch (_) {
      return false;
    }
  }

  /// After a local edit was committed together with its pending intent, show it.
  void adoptLocalSnapshot(NativeWorkspaceSnapshot saved) {
    _hiddenEntries = null;
    final database = _session?.database;
    if (_disposed ||
        database == null ||
        _logoutWriterDenied(_session) ||
        phase != NativeOfflineWorkspacePhase.ready ||
        _unlocked?.call() != true) {
      throw StateError('Local workspace unavailable');
    }
    if (saved.ownerId != database.owner ||
        saved.installId != database.install ||
        saved.epoch != database.epoch) {
      throw StateError('Local workspace projection scope mismatch');
    }
    _adoptProjection(saved);
  }

  void _adoptProjection(NativeWorkspaceSnapshot saved) {
    // A metadata-only edit keeps eligible codes, but a removal or a changed
    // digit policy must never let a previous period return on reappearance.
    _local = _eligibleLocalCodes(saved, _local);
    _setDisplayProjection(saved);
    notifyListeners();
  }

  // A metadata-only republish is not a new authorization. Any changed entry
  // eligibility invalidates old period proofs, even if later restored.
  void _setDisplayProjection(NativeWorkspaceSnapshot saved) {
    final previous = _snapshot;
    if (previous == null ||
        previous.ownerId != saved.ownerId ||
        previous.installId != saved.installId ||
        previous.epoch != saved.epoch ||
        !mapEquals(_displayPolicy(previous), _displayPolicy(saved))) {
      _displayProjectionRevision++;
    }
    _snapshot = saved;
  }

  static Map<String, int?> _displayPolicy(NativeWorkspaceSnapshot saved) => {
    for (final entry in saved.entries)
      if (entry.manage && entry.totp) entry.id: entry.expectedDigits,
  };

  static List<ReceivedCode> _eligibleLocalCodes(
    NativeWorkspaceSnapshot saved,
    Iterable<ReceivedCode> codes,
  ) {
    final authorized = _displayPolicy(saved);
    return List.unmodifiable(
      codes.where((code) {
        if (!authorized.containsKey(code.entryId)) return false;
        final expected = authorized[code.entryId];
        return expected == null || expected == code.value.length;
      }),
    );
  }

  void lock() {
    ++_generation;
    _custodyCleanupPending = false;
    _codes?.close();
    _codes = null;
    _custody = null;
    _session?.close();
    _session = null;
    _unlocked = null;
    _uploadOnly = false;
    _settlingRetiredQueue = false;
    _snapshot = null;
    _local = const [];
    phase = NativeOfflineWorkspacePhase.locked;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    lock();
    super.dispose();
  }

  @override
  String toString() => 'NativeOfflineWorkspaceRuntime(redacted)';
}
