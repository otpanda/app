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
import 'pending_add_store.dart';
import 'secret_store.dart';

enum NativeOfflineWorkspacePhase { locked, opening, ready, unavailable }

/// Local display lifetime, independent of the server login lifetime. Admission
/// comes from durable native owner/install/epoch state plus local app unlock.
/// Does not restore a session, enroll, provision, sync or grant management.
final class NativeOfflineWorkspaceRuntime extends ChangeNotifier {
  NativeOfflineWorkspaceRuntime({required this.clock});
  final int Function() clock;
  NativeOfflineWorkspacePhase phase = NativeOfflineWorkspacePhase.locked;
  NativeWorkspaceSnapshot? _snapshot;
  NativeWorkspaceUnlockSession? _session;
  NativeWorkspaceCodeReader? _codes;
  ({
    NativeWorkspaceSnapshot snapshot,
    LocalCodesDisplayScope mount,
    Object? admissionScope,
    NativeWorkspaceCodeReader reader,
    void Function() unlisten,
  })?
  _displayReader;

  void clearDisplayReuse() {
    final existing = _displayReader;
    _displayReader = null;
    existing?.unlisten();
    existing?.reader.close();
  }

  int _generation = 0;
  bool _disposed = false;
  bool Function()? _unlocked;
  List<ReceivedCode> _local = const [];
  NativeSeedCustody? _custody;
  int _epoch = 0;
  final _retiredThrough = <String, int>{};
  final _checkingErase = <String, int>{};

  /// A presentation fence only. Do not treat an in-flight or unreadable
  /// opt-out as a confirmed retirement, and do not suspend newer epochs.
  void setEraseCheck(String owner, int? through) {
    if (_disposed || _checkingErase[owner] == through) return;
    clearDisplayReuse();
    if (through == null) {
      _checkingErase.remove(owner);
    } else {
      _checkingErase[owner] = through;
    }
    notifyListeners();
  }

  bool _localDenied(String owner, int epoch) =>
      epoch <= (_retiredThrough[owner] ?? -1) ||
      _eraseCheckPending(owner, epoch);

  bool _eraseCheckPending(String owner, int epoch) =>
      epoch <= (_checkingErase[owner] ?? -1);

  void retireLocalCodesThrough(String owner, int epoch) {
    if (_disposed || epoch <= (_retiredThrough[owner] ?? -1)) return;
    _retiredThrough[owner] = epoch;
    if (_snapshot?.ownerId == owner && _epoch <= epoch) {
      clearDisplayReuse();
      _codes?.close();
      _codes = null;
      _local = const [];
    }
    notifyListeners();
  }

  NativeWorkspaceSnapshot? get snapshot =>
      phase == NativeOfflineWorkspacePhase.ready && _unlocked?.call() == true
      ? _snapshot
      : null;

  /// The durable queue of offline metadata edits, only while the workspace is
  /// open and the app is unlocked. A new wrapper each call; state lives in the
  /// encrypted database.
  DurableWorkspaceSyncStore? get syncStore {
    final session = _session;
    if (session == null ||
        phase != NativeOfflineWorkspacePhase.ready ||
        _unlocked?.call() != true) {
      return null;
    }
    return DurableWorkspaceSyncStore(DurableWorkspaceEdits(session.database));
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
  int get pendingChangeCount {
    try {
      return (syncStore?.pending().length ?? 0) + (pendingAdds?.count() ?? 0);
    } catch (_) {
      return 0;
    }
  }

  /// Keys added offline that the server has not confirmed yet.
  PendingAddStore? get pendingAdds {
    final session = _session;
    if (session == null ||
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
  }) async {
    final session = _session, saved = snapshot, custody = _custody;
    final store = pendingAdds;
    if (session == null ||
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
    final next = _withEntries(saved, [for (final p in batch) p.toEntry()]);
    try {
      store.addBatch(
        batch,
        alsoInTransaction: () =>
            session.database.put('snapshot', 'ui', next.toJson()),
      );
    } catch (_) {
      return false;
    }
    final done = <PendingAdd>[];
    try {
      for (final p in batch) {
        await _provision(custody, p);
        done.add(p);
      }
    } catch (_) {
      for (final p in done) {
        try {
          await custody.delete(saved.ownerId, p.localId, seedVersion: 1);
        } catch (_) {}
      }
      try {
        store.remove(
          [for (final p in batch) p.localId],
          alsoInTransaction: () =>
              session.database.put('snapshot', 'ui', saved.toJson()),
        );
      } catch (_) {}
      return false;
    }
    if (_disposed || _session != session) return true;
    _adoptProjection(next);
    await refreshLocalCodes();
    return true;
  }

  Future<void> _provision(NativeSeedCustody custody, PendingAdd p) async {
    final seed = p.secretBytes();
    try {
      await custody.provision(
        ownerId: _snapshot!.ownerId,
        entryId: p.localId,
        seedVersion: 1,
        algorithm: p.algorithm,
        digits: p.digits,
        period: p.period,
        seed: seed,
        epoch: _epoch,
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
    post,
  ) async {
    if (_uploading) return 0;
    _uploading = true;
    var confirmed = 0;
    try {
      while (true) {
        final session = _session, store = pendingAdds;
        if (session == null || store == null || _disposed) return confirmed;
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
        if (_disposed || _session != session) return confirmed;
        final ids = reply.body?['entryIds'];
        final saved =
            (reply.status == 200 || reply.status == 201) &&
            reply.body?['status'] == 'saved' &&
            ids is List &&
            ids.length == batch.length &&
            ids.every((x) => x is String && x.isNotEmpty) &&
            ids.toSet().length == ids.length;
        // Not confirmed: kept on this device and retried later.
        if (!saved) {
          return confirmed;
        }
        await _finishUpload(batch);
        confirmed += batch.length;
      }
    } finally {
      _uploading = false;
    }
  }

  /// The server has the batch. Drop the queue copies and the local list entries
  /// in one transaction, then the local custody entries. The server's own
  /// entries arrive through the normal sync. If the app dies in between, a
  /// leftover custody entry is not in the list (so shows nothing) and is
  /// removed on the next open.
  Future<void> _finishUpload(List<PendingAdd> batch) async {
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
      alsoInTransaction: () =>
          session.database.put('snapshot', 'ui', next.toJson()),
    );
    if (custody != null) {
      for (final id in ids) {
        try {
          await custody.delete(saved.ownerId, id, seedVersion: 1);
        } catch (_) {}
      }
    }
    if (_disposed || _session != session) return;
    _adoptProjection(next);
    await refreshLocalCodes();
  }

  /// After a crash between saving a pending add and putting its key into
  /// custody, the key is provisioned again from the pending record. A key that
  /// is already in custody is left alone.
  Future<void> restorePendingCustody() async {
    final custody = _custody, store = pendingAdds, saved = snapshot;
    if (custody == null || store == null || saved == null) return;
    try {
      final catalog = await custody.readCatalog(saved.ownerId);
      final have = {for (final e in catalog.entries) e.entryId};
      final pending = store.list();
      for (final p in pending) {
        if (!have.contains(p.localId)) await _provision(custody, p);
      }
      // Left over from a crash after the server confirmed a key.
      final keep = {for (final p in pending) p.localId};
      for (final id in have) {
        if (id.startsWith('local-') && !keep.contains(id)) {
          await custody.delete(saved.ownerId, id, seedVersion: 1);
        }
      }
      await refreshLocalCodes();
    } catch (_) {}
  }

  /// A fresh server snapshot must not drop keys that only exist here yet.
  NativeWorkspaceSnapshot _keepPending(NativeWorkspaceSnapshot incoming) {
    try {
      final pending = pendingAdds?.list() ?? const <PendingAdd>[];
      final have = {for (final e in incoming.entries) e.id};
      final extra = [
        for (final p in pending)
          if (!have.contains(p.localId)) p.toEntry(),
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
  }) async {
    lock();
    if (_disposed) return;
    final generation = _generation;
    _unlocked = stillLocallyUnlocked;
    _custody = custody;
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
      clearDisplayReuse();
      _snapshot = saved;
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
            [6, 7, 8].contains(e.digits) &&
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

  /// The expiry display renews a fresh custody proof for a single period,
  /// never from the mixed local/server batch route or disk. Reuse can only
  /// happen within the exact admitted mount and native unlock lifetime.
  Future<LocalDisplayResult?> readLocalDisplay(
    String owner, {
    LocalCodesDisplayScope? mount,
    Object? admissionScope,
  }) async {
    final saved = snapshot, custody = _custody, generation = _generation;
    if (saved == null || custody == null || owner != saved.ownerId) return null;
    bool current() =>
        !_disposed &&
        generation == _generation &&
        (mount?.active ?? true) &&
        identical(snapshot, saved) &&
        !_localDenied(owner, saved.epoch);
    if (!current()) return null;
    final old = _displayReader;
    final caching = mount != null && custody is NativeDisplayCodeCustody;
    final NativeWorkspaceCodeReader reader;
    if (caching &&
        old != null &&
        identical(old.snapshot, saved) &&
        identical(old.mount, mount) &&
        old.admissionScope == admissionScope) {
      reader = old.reader;
    } else {
      if (caching) clearDisplayReuse();
      reader = NativeWorkspaceCodeReader(
        custody: custody,
        owner: owner,
        epoch: saved.epoch,
        stillUnlocked: current,
        clock: clock,
        reuseWithinPeriod: caching,
      );
      if (mount != null && caching) {
        final unlisten = mount.onClose(() {
          if (identical(_displayReader?.reader, reader)) clearDisplayReuse();
        });
        _displayReader = (
          snapshot: saved,
          mount: mount,
          admissionScope: admissionScope,
          reader: reader,
          unlisten: unlisten,
        );
      }
    }
    bool proofCurrent() =>
        current() && (!caching || identical(_displayReader?.reader, reader));
    try {
      final entries = saved.entries.where((e) => e.manage && e.totp);
      final read = await reader.readWithRouting(entries);
      if (!proofCurrent()) return null;
      return (
        codes: _eligibleLocalCodes(saved, read.codes),
        routing: Map<String, int>.unmodifiable({
          for (final entry in entries)
            if (read.routing[entry.id] case final int digits
                when entry.expectedDigits == null ||
                    entry.expectedDigits == digits)
              entry.id: digits,
        }),
        current: proofCurrent,
      );
    } catch (_) {
      return null;
    } finally {
      if (!caching) reader.close();
    }
  }

  Future<void> refreshLocalCodes() async {
    final reader = _codes, saved = snapshot, generation = _generation;
    if (reader == null ||
        saved == null ||
        _localDenied(saved.ownerId, saved.epoch)) {
      return;
    }
    try {
      final codes = await reader.read(saved.entries.where((e) => e.manage));
      if (_disposed ||
          generation != _generation ||
          snapshot != saved ||
          _localDenied(saved.ownerId, saved.epoch)) {
        return;
      }
      _local = _eligibleLocalCodes(saved, codes);
    } catch (_) {
      if (_disposed || generation != _generation) return;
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
        phase != NativeOfflineWorkspacePhase.ready ||
        _unlocked?.call() != true) {
      throw StateError('Local workspace unavailable');
    }
    final kept = _keepPending(saved);
    session.cache.save(kept);
    clearDisplayReuse();
    _snapshot = kept;
    _local = const [];
    notifyListeners();
  }

  /// After a local edit was committed together with its pending intent, show it.
  void adoptLocalSnapshot(NativeWorkspaceSnapshot saved) {
    final database = _session?.database;
    if (_disposed ||
        database == null ||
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
    clearDisplayReuse();
    _snapshot = saved;
    notifyListeners();
  }

  static List<ReceivedCode> _eligibleLocalCodes(
    NativeWorkspaceSnapshot saved,
    Iterable<ReceivedCode> codes,
  ) {
    final authorized = {
      for (final entry in saved.entries)
        if (entry.manage && entry.totp) entry.id: entry.expectedDigits,
    };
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
    clearDisplayReuse();
    _codes?.close();
    _codes = null;
    _custody = null;
    _session?.close();
    _session = null;
    _unlocked = null;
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
