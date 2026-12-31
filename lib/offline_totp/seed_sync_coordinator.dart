import 'dart:async';

import 'native_seed_custody.dart';
import 'seed_sync_channel.dart';
import 'seed_sync_http.dart';

/// Inactive, unregistered orchestration of one seed-sync pull for the settled
/// contract: fresh key-signed snapshot, custody reconcile, then signed batches
/// whose sealed entries native opens straight into custody. Nothing here creates
/// a platform host, HTTP client, timer or session, and nothing schedules a run.
///
/// Rules this file enforces:
///  * Native owns every key, ephemeral key, proof, clock and sealed open. Dart
///    only carries opaque strings between the server and native. No seed byte,
///    private key or plaintext is an input or output here, and no secret store
///    is created.
///  * A fresh signed snapshot is applied to custody BEFORE any pull of the same
///    run. Pulls ask only for entries custody reported as needing a newer
///    version, at the exact version the snapshot listed.
///  * The enrollment must be CONFIRMED in native's journal, for the install the
///    caller named. The journal key id and generation, the owner's local epoch
///    and enabled flag, and the caller's own signed-in/sync-enabled check are
///    re-read before every step that spends a challenge, signs, releases or
///    opens. Any change stops the run with nothing further sent or opened.
///  * Nothing is retried, replaced, reset, erased or purged. A server answer of
///    `key-revoked` or `generation-changed` (only ever sent after a verified
///    signature) is reported as such. Acting on it is the caller's call, through
///    the key-signed status path, never from here.
///  * Every failure after a mutation is an unknown outcome. The run stops, the
///    native batch handle is abandoned (finish is best-effort cleanup only), and
///    the next run starts again from a fresh snapshot and a fresh custody read.

enum SeedSyncOutcome {
  /// Everything custody asked for was provisioned in this run, nothing else
  /// outstanding that this run could do.
  synced,

  /// Reconcile applied, but something stays outstanding: entries the server
  /// could not seal (stale, removed, unsupported), entries beyond a stop, or a
  /// physical delete still pending. Another run decides. See the result lists.
  partial,

  /// The server snapshot is revision 0 with no entries: nothing is authorized,
  /// custody was not touched (it refuses revision 0).
  emptyOwner,

  /// No confirmed enrollment for this owner (none, or prepared/signed only).
  notEnrolled,

  /// The journal belongs to another install id than the caller's.
  installMismatch,

  /// Signed out, switched, sync disabled, epoch moved or the enrollment
  /// changed before or during the run. Nothing was sent after.
  notCurrent,

  /// Verified server answer for our key. NOT acted on here.
  keyRevoked,
  generationChanged,

  /// A server challenge or answer disagrees with what native or the caller
  /// knows (owner, key, device, generation, epoch). Treat as hostile; nothing
  /// further was sent.
  challengeMismatch,

  /// Server or network unavailable, or an opaque refusal. Unknown outcome of
  /// whatever the failed request was; nothing is assumed released or not.
  serverUnavailable,

  /// A 200 reply that is not exactly the contract. Hostile or incompatible.
  serverMalformed,

  /// Native refused or is unavailable before anything was provisioned.
  nativeUnavailable,

  /// Custody reconcile refused: the snapshot is not newer than the last applied
  /// one (see the staleSnapshot note in the result).
  staleSnapshot,

  /// Custody refused the snapshot as invalid, or the owner is opted out/epoch
  /// differs. Nothing was applied.
  custodyRefused,

  /// The server could not list the whole vault (`complete: false`): it holds
  /// more entries than one snapshot carries. Nothing is pulled, because what it
  /// did list would be published as if it were the whole set.
  snapshotIncomplete,

  /// The owner's snapshot changed every time the read was paged: each page
  /// belonged to a different snapshot, so no whole set was ever read. Nothing
  /// was applied and nothing was opened; another run decides.
  snapshotMoved,

  /// The server kept asking us to slow down until the run's wait budget ran out.
  /// Every 429 is answered before the service, so nothing was consumed, sealed
  /// or stored: this is "come back later", never a failure of the account.
  rateLimited,

  /// A custody or native mutation failed with an unknown outcome. Re-read
  /// durable state before anything else.
  unknownOutcome,
}

enum SeedSyncEntryState {
  provisioned,

  /// The server answered stale, removed or unsupported for it. Consumed natively.
  skipped,

  /// Native open or the batch failed for it (see [SeedSyncEntryResult.failure]).
  failed,

  /// Never requested: a stop, or the entry is not provisionable.
  notAttempted,
}

final class SeedSyncEntryResult {
  const SeedSyncEntryResult(
    this.entryId,
    this.state, {
    this.serverStatus,
    this.failure,
  });
  final String entryId;
  final SeedSyncEntryState state;
  final SeedSyncResultStatus? serverStatus;
  final SeedSyncFailureKind? failure;
}

final class SeedSyncResult {
  SeedSyncResult(
    this.outcome, {
    this.revision,
    this.removed = const [],
    this.superseded = const [],
    this.pendingPurge = const [],
    this.unprovisionable = const [],
    List<SeedSyncEntryResult> entries = const [],
  }) : entries = List.unmodifiable(entries);
  final SeedSyncOutcome outcome;

  /// Revision of the snapshot custody applied, when it did.
  final int? revision;
  final List<String> removed, superseded, pendingPurge;

  /// Needed by custody but the server listed them as unsupported or not at all.
  final List<String> unprovisionable;
  final List<SeedSyncEntryResult> entries;
  @override
  String toString() => 'SeedSyncResult(${outcome.name})';
}

/// What the caller already knows and must keep current. [deviceId] is optional:
/// when given it must equal the server session's device id, otherwise the one the
/// first signed challenge states is used for the whole run.
final class SeedSyncScope {
  const SeedSyncScope({
    required this.owner,
    required this.installId,
    required this.epoch,
    this.deviceId,
  });
  final String owner, installId;
  final int epoch;
  final String? deviceId;
  bool sameAs(SeedSyncScope o) =>
      owner == o.owner &&
      installId == o.installId &&
      epoch == o.epoch &&
      deviceId == o.deviceId;
}

/// Whether [owner] is still the signed-in owner with key sync enabled.
typedef SeedSyncCurrent = Future<bool> Function(String owner);

abstract interface class SeedSyncNative {
  Future<SeedEnrollmentJournal?> journal(String owner);
  Future<String> snapshotProof({
    required String owner,
    required String keyId,
    required String deviceId,
    required int generation,
    required int epoch,
    required String challenge,
    required int expiresAt,
  });
  /// Signature over a `seed-sync-ready` challenge, once custody published the
  /// whole set this run was served.
  Future<String> readyProof({
    required String owner,
    required String keyId,
    required String deviceId,
    required int generation,
    required String challenge,
    required int expiresAt,
  });
  Future<SeedBatchStart> begin({
    required String owner,
    required String deviceId,
    required int generation,
    required int epoch,
    required int revision,
    required List<SeedBatchEntry> entries,
  });
  Future<void> bind(
    String handleId, {
    required String challenge,
    required int expiresAt,
  });
  Future<String> signBatch(String handleId);
  Future<List<String>> openAll(
    String handleId, {
    required String serverPublicKey,
    required List<({String entryId, String nonce, String ciphertext})> entries,
  });
  Future<List<String>> skip(String handleId, String entryId);
  Future<void> finish(String handleId);

  /// Publishes every batch staged in this run in one custody save. Nothing is
  /// visible to any read path before it.
  Future<int> commitBatch({
    required String owner,
    required int epoch,
    required int revision,
    required int generation,
  });

  /// Drops a staged pull: at the start of every run, and whenever a run cannot
  /// commit. Nothing was visible, so this changes no read path.
  Future<void> discardStage(String owner);
}

final class SeedSyncNativeAdapter implements SeedSyncNative {
  SeedSyncNativeAdapter(this.channel);
  final SeedSyncChannel channel;
  @override
  Future<SeedEnrollmentJournal?> journal(String owner) =>
      channel.enrollmentJournal(owner);
  @override
  Future<String> snapshotProof({
    required String owner,
    required String keyId,
    required String deviceId,
    required int generation,
    required int epoch,
    required String challenge,
    required int expiresAt,
  }) => channel.snapshotProof(
    owner: owner,
    keyId: keyId,
    deviceId: deviceId,
    generation: generation,
    epoch: epoch,
    challenge: challenge,
    expiresAt: expiresAt,
  );
  @override
  Future<String> readyProof({
    required String owner,
    required String keyId,
    required String deviceId,
    required int generation,
    required String challenge,
    required int expiresAt,
  }) => channel.readyProof(
    owner: owner,
    keyId: keyId,
    deviceId: deviceId,
    generation: generation,
    challenge: challenge,
    expiresAt: expiresAt,
  );
  @override
  Future<SeedBatchStart> begin({
    required String owner,
    required String deviceId,
    required int generation,
    required int epoch,
    required int revision,
    required List<SeedBatchEntry> entries,
  }) => channel.begin(
    owner: owner,
    deviceId: deviceId,
    generation: generation,
    epoch: epoch,
    revision: revision,
    entries: entries,
  );
  @override
  Future<void> bind(
    String handleId, {
    required String challenge,
    required int expiresAt,
  }) => channel.bind(handleId, challenge: challenge, expiresAt: expiresAt);
  @override
  Future<String> signBatch(String handleId) => channel.signBatch(handleId);
  @override
  Future<List<String>> openAll(
    String handleId, {
    required String serverPublicKey,
    required List<({String entryId, String nonce, String ciphertext})> entries,
  }) => channel.openAll(
    handleId,
    serverPublicKey: serverPublicKey,
    entries: entries,
  );
  @override
  Future<List<String>> skip(String handleId, String entryId) =>
      channel.skip(handleId, entryId);
  @override
  Future<void> finish(String handleId) => channel.finish(handleId);
  @override
  Future<int> commitBatch({
    required String owner,
    required int epoch,
    required int revision,
    required int generation,
  }) => channel.commitBatch(
    owner: owner,
    epoch: epoch,
    revision: revision,
    generation: generation,
  );
  @override
  Future<void> discardStage(String owner) => channel.discardStage(owner);
}

/// Thrown internally to end a run with one outcome.
/// One snapshot, read to the end across however many pages it took.
typedef _PagedSnapshot = ({
  List<SeedSyncSnapshotEntry> entries,
  Map<String, String> unsupported,
  Map<String, int> tombstones,
  int revision,
  bool complete,
  String deviceId,
  int maxBatch,
});

/// How many times a paged snapshot read restarts after the owner's snapshot
/// moved, and how many pages one read may take (1000 rows per page server-side).
const _maxSnapshotAttempts = 3;
const _maxSnapshotPages = 100;

/// How long a run waits out the route's pacing before it gives up and leaves the
/// rest for another run. The route answers 429 before the service, so waiting
/// costs nothing but time; the budget is bounded so a hostile or broken pacing
/// answer cannot hold a setup open for ever.
const _rateLimitWaits = <Duration>[
  Duration(seconds: 5),
  Duration(seconds: 15),
  Duration(seconds: 45),
];

final class _Stop implements Exception {
  _Stop(this.outcome);
  final SeedSyncOutcome outcome;
}

/// Where a run is, for a surface that shows its progress. A report is a hint,
/// never authority: the run's own checks still decide everything.
enum SeedSyncStage { listing, downloading, saving, waiting }

final class SeedSyncCoordinator {
  SeedSyncCoordinator({
    required this._api,
    required this._native,
    required this._custody,
    required this._current,
    void Function(SeedSyncStage stage, int? codes)? onStage,
    Future<void> Function(Duration)? wait,
    void Function(String)? onDiagnostic,
  }) : _stage = onStage,
       _wait = wait ?? Future<void>.delayed,
       _diagnostic = onDiagnostic;
  final SeedSyncPullApi _api;
  final SeedSyncNative _native;
  final NativeSeedCustody _custody;
  final SeedSyncCurrent _current;
  final void Function(SeedSyncStage stage, int? codes)? _stage;
  final Future<void> Function(Duration) _wait;
  final void Function(String)? _diagnostic;

  Future<SeedSyncResult>? _running;
  SeedSyncScope? _runningScope;
  Future<void> _tail = Future<void>.value();

  /// One pull. Concurrent callers with the same scope share the run; a different
  /// scope waits for it. Never throws.
  Future<SeedSyncResult> sync(SeedSyncScope scope) {
    final running = _running;
    if (running != null && _runningScope!.sameAs(scope)) return running;
    final run = _tail
        .then((_) => _runWithStaleRetry(scope))
        .catchError(
          (Object _) => SeedSyncResult(SeedSyncOutcome.unknownOutcome),
        );
    _tail = run.then<void>((_) {});
    _running = run;
    _runningScope = scope;
    run.whenComplete(() {
      if (identical(_running, run)) {
        _running = null;
        _runningScope = null;
      }
    });
    return run;
  }

  /// A pull built on a snapshot that moved under it comes back stale, with
  /// nothing sealed. That is not a setup failure: take a fresh snapshot and pull
  /// again. One retry, so a vault that keeps rotating ends the run instead of
  /// looping; the retry is inside the seed budget and is never refused.
  Future<SeedSyncResult> _runWithStaleRetry(SeedSyncScope scope) async {
    final first = await _run(scope);
    if (first.outcome != SeedSyncOutcome.staleSnapshot) return first;
    return _run(scope);
  }

  /// Re-reads everything a step depends on. Throws [_Stop].
  Future<SeedEnrollmentJournal> _check(
    SeedSyncScope scope,
    SeedEnrollmentJournal? pinned,
  ) async {
    bool signedIn;
    CustodyOwnerState state;
    SeedEnrollmentJournal? journal;
    try {
      signedIn = await _current(scope.owner);
      state = await _custody.readOwnerState(scope.owner);
      journal = await _native.journal(scope.owner);
    } catch (e) {
      // This refusal ends the pull before a single request, so from outside it
      // is indistinguishable from "nothing to do". Name it.
      _diagnostic?.call('offline pull: custody or journal read failed ($e)');
      throw _Stop(SeedSyncOutcome.nativeUnavailable);
    }
    if (!signedIn || !state.enabled || state.epoch != scope.epoch) {
      throw _Stop(SeedSyncOutcome.notCurrent);
    }
    if (journal == null || journal.phase != SeedEnrollmentPhase.confirmed) {
      throw _Stop(
        pinned == null
            ? SeedSyncOutcome.notEnrolled
            : SeedSyncOutcome.notCurrent,
      );
    }
    if (journal.installId != scope.installId) {
      throw _Stop(
        pinned == null
            ? SeedSyncOutcome.installMismatch
            : SeedSyncOutcome.notCurrent,
      );
    }
    if (pinned != null &&
        (journal.keyId != pinned.keyId ||
            journal.generation != pinned.generation ||
            journal.installId != pinned.installId)) {
      throw _Stop(SeedSyncOutcome.notCurrent);
    }
    return journal;
  }

  Future<T> _server<T>(Future<T> Function() call) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await call();
      } on SeedSyncPullException catch (e) {
        // A 429 is pacing, answered before the service: the same step can simply
        // be sent again once the wait is over. A run that spends the whole
        // budget leaves the rest for later rather than failing the account.
        if (e.reason == SeedSyncPullFailure.rateLimited) {
          if (attempt >= _rateLimitWaits.length) {
            throw _Stop(SeedSyncOutcome.rateLimited);
          }
          // Say so while we wait: a quiet dialog for up to 65 s reads as a hang.
          // The budget can outlive the one-use challenge or the 150 s native
          // handle this step belongs to; that fails cleanly as unavailable on
          // the next send, never as a partial publish.
          _stage?.call(SeedSyncStage.waiting, null);
          await _wait(_rateLimitWaits[attempt]);
          continue;
        }
        throw _Stop(switch (e.reason) {
          SeedSyncPullFailure.shape => SeedSyncOutcome.serverMalformed,
          SeedSyncPullFailure.snapshotMoved => SeedSyncOutcome.snapshotMoved,
          SeedSyncPullFailure.unavailable => SeedSyncOutcome.serverUnavailable,
          SeedSyncPullFailure.rateLimited => SeedSyncOutcome.rateLimited,
        });
      } on SeedSyncSignedStateException catch (e) {
        throw _Stop(
          e.state == SeedSyncSignedState.keyRevoked
              ? SeedSyncOutcome.keyRevoked
              : SeedSyncOutcome.generationChanged,
        );
      } on ArgumentError {
        throw _Stop(SeedSyncOutcome.serverMalformed);
      } catch (_) {
        throw _Stop(SeedSyncOutcome.serverUnavailable);
      }
    }
  }

  /// A snapshot read to the end, across however many pages the server needs.
  /// Pages belong to one snapshot: the revision is the first page's and never
  /// changes, the cursor is echoed unchanged and never parsed, and the set is
  /// complete only when the last page says so. A page refused because the
  /// snapshot moved restarts the whole read, because nothing has been applied
  /// yet: the snapshot is applied to custody only once it is whole.
  Future<_PagedSnapshot> _snapshot(
    SeedSyncScope scope,
    SeedEnrollmentJournal pinned,
  ) async {
    for (var attempt = 1; ; attempt++) {
      try {
        return await _pages(scope, pinned);
      } on _Stop catch (s) {
        // A snapshot that moves while it is read is not a failure of this run:
        // restart from the first page. After a few restarts the owner is simply
        // too busy to read whole, and another run decides.
        if (s.outcome != SeedSyncOutcome.snapshotMoved ||
            attempt >= _maxSnapshotAttempts) {
          rethrow;
        }
      }
    }
  }

  Future<_PagedSnapshot> _pages(
    SeedSyncScope scope,
    SeedEnrollmentJournal pinned,
  ) async {
    final entries = <SeedSyncSnapshotEntry>[];
    final unsupported = <String, String>{};
    final tombstones = <String, int>{};
    final seen = <String>{};
    String? cursor, deviceId;
    int? revision, maxBatch;
    var complete = false, pages = 0;
    while (true) {
      final challenge = await _server(
        () => _api.snapshotBegin(keyId: pinned.keyId, epoch: scope.epoch),
      );
      if (challenge.ownerId != scope.owner ||
          challenge.generation != pinned.generation ||
          (scope.deviceId != null && challenge.deviceId != scope.deviceId) ||
          (deviceId != null && challenge.deviceId != deviceId)) {
        throw _Stop(SeedSyncOutcome.challengeMismatch);
      }
      deviceId ??= challenge.deviceId;
      await _check(scope, pinned);
      String proof;
      try {
        proof = await _native.snapshotProof(
          owner: scope.owner,
          keyId: pinned.keyId,
          deviceId: challenge.deviceId,
          generation: pinned.generation,
          epoch: scope.epoch,
          challenge: challenge.challenge,
          expiresAt: challenge.expiresAt,
        );
      } catch (_) {
        throw _Stop(SeedSyncOutcome.nativeUnavailable);
      }
      await _check(scope, pinned);
      final page = await _server(
        () => _api.snapshotFinish(
          challenge: challenge,
          signature: proof,
          page: true,
          after: cursor,
        ),
      );
      pages++;
      if (page.ownerId != scope.owner ||
          page.deviceId != deviceId ||
          page.epoch != scope.epoch) {
        throw _Stop(SeedSyncOutcome.serverMalformed);
      }
      if (revision == null) {
        revision = page.revision;
        maxBatch = page.maxBatch;
      } else if (page.revision != revision) {
        // The server binds the cursor to the snapshot; a page from another
        // revision means the read is not one set. Restart it.
        throw _Stop(SeedSyncOutcome.snapshotMoved);
      }
      for (final e in page.entries) {
        if (!seen.add(e.entryId)) throw _Stop(SeedSyncOutcome.serverMalformed);
        entries.add(e);
      }
      for (final u in page.unsupported.entries) {
        if (!seen.add(u.key)) throw _Stop(SeedSyncOutcome.serverMalformed);
        unsupported[u.key] = u.value;
      }
      for (final t in page.tombstones.entries) {
        // The server lists one row per deletion: the floor is the highest.
        if ((tombstones[t.key] ?? 0) < t.value) tombstones[t.key] = t.value;
      }
      complete = page.complete;
      final next = page.nextAfter;
      if (next == null) break;
      // A cursor that does not advance would read the same page for ever.
      if (next == cursor || pages >= _maxSnapshotPages) {
        throw _Stop(SeedSyncOutcome.serverMalformed);
      }
      cursor = next;
    }
    return (
      entries: entries,
      unsupported: unsupported,
      tombstones: tombstones,
      revision: revision,
      complete: complete,
      deviceId: deviceId,
      maxBatch: maxBatch!,
    );
  }

  Future<SeedSyncResult> _run(SeedSyncScope scope) async {
    var journal = await _guarded(() => _check(scope, null));
    if (journal is _Stop) return SeedSyncResult(journal.outcome);
    // A staged pull from an earlier run can never be committed: it was read from a
    // snapshot this run is about to replace. Drop it before anything else.
    try {
      await _native.discardStage(scope.owner);
    } catch (e) {
      _diagnostic?.call('offline pull: dropping a staged read failed ($e)');
      return SeedSyncResult(SeedSyncOutcome.nativeUnavailable);
    }
    final pinned = journal as SeedEnrollmentJournal;
    int? revision;
    var removed = <String>[],
        superseded = <String>[],
        pendingPurge = <String>[];
    var unprovisionable = <String>[];
    final entries = <SeedSyncEntryResult>[];
    SeedSyncOutcome? stopped;
    try {
      // 1. Fresh signed snapshot, however many pages it takes.
      final snapshot = await _snapshot(scope, pinned);
      final deviceId = snapshot.deviceId;
      revision = snapshot.revision;
      // How many codes the server listed is the only honest count a pull can
      // show; it is known here, before anything is opened.
      _stage?.call(SeedSyncStage.listing, snapshot.entries.length);

      // 2. Apply to custody before any pull.
      await _check(scope, pinned);
      if (snapshot.revision == 0) {
        if (snapshot.entries.isNotEmpty || snapshot.tombstones.isNotEmpty) {
          throw _Stop(SeedSyncOutcome.serverMalformed);
        }
        return SeedSyncResult(SeedSyncOutcome.emptyOwner, revision: 0);
      }
      ReconcileResult reconciled;
      try {
        reconciled = await _custody.reconcile(
          scope.owner,
          CustodySnapshot(
            epoch: scope.epoch,
            revision: snapshot.revision,
            complete: snapshot.complete,
            versions: {
              for (final e in snapshot.entries) e.entryId: e.seedVersion,
            },
            tombstones: snapshot.tombstones,
            preserve: snapshot.unsupported.keys.toSet(),
          ),
        );
      } on CustodyException catch (e) {
        throw _Stop(switch (e.error) {
          CustodyError.staleSnapshot => SeedSyncOutcome.staleSnapshot,
          CustodyError.invalidSnapshot ||
          CustodyError.disabled ||
          CustodyError.staleEpoch ||
          CustodyError.epochMismatch => SeedSyncOutcome.custodyRefused,
          _ => SeedSyncOutcome.unknownOutcome,
        });
      } catch (_) {
        throw _Stop(SeedSyncOutcome.unknownOutcome);
      }
      removed = reconciled.removed;
      superseded = reconciled.superseded;
      pendingPurge = reconciled.pendingPurge;

      // The server says it could not list the whole vault. Pulling what it did
      // list would publish a partial local set as if it were whole, which is
      // exactly what this pull must never do. Stop before anything is opened.
      if (!snapshot.complete) {
        for (final id in reconciled.needsProvision) {
          entries.add(
            SeedSyncEntryResult(id, SeedSyncEntryState.notAttempted),
          );
        }
        return SeedSyncResult(
          SeedSyncOutcome.snapshotIncomplete,
          revision: revision,
          removed: removed,
          superseded: superseded,
          pendingPurge: pendingPurge,
          unprovisionable: unprovisionable,
          entries: entries,
        );
      }

      // 3. Pull only what custody needs, at the snapshot's exact versions.
      final byId = {for (final e in snapshot.entries) e.entryId: e};
      final need = [...reconciled.needsProvision]..sort();
      final pull = <SeedSyncSnapshotEntry>[];
      for (final id in need) {
        final e = byId[id];
        if (e == null) {
          unprovisionable.add(id);
          entries.add(SeedSyncEntryResult(id, SeedSyncEntryState.notAttempted));
        } else {
          pull.add(e);
        }
      }
      // The pull is as many batches as the vault needs, and nothing is published
      // until every one of them is in: custody stages each batch and the commit
      // writes the whole set in one save. So a large vault costs more requests,
      // never a smaller vault and never a partial local set.
      if (pull.isNotEmpty) {
        _stage?.call(SeedSyncStage.downloading, 0);
        for (var i = 0; i < pull.length; i += snapshot.maxBatch) {
          final end = i + snapshot.maxBatch;
          final chunk = pull.sublist(i, end < pull.length ? end : pull.length);
          stopped = await _batch(
            scope,
            pinned,
            deviceId,
            chunk,
            entries,
            revision: snapshot.revision,
          );
          if (stopped != null) break;
          // Progress is cumulative across batches: the dialog counts codes, and a
          // per-batch count would show the last batch's size as the whole pull.
          _stage?.call(SeedSyncStage.downloading, i + chunk.length);
        }
        if (stopped == null) {
          // The last check before the one call that publishes: a cancel that landed
          // after the last batch must not be followed by a commit the dialog has
          // already told the user did nothing.
          await _check(scope, pinned);
          _stage?.call(SeedSyncStage.saving, pull.length);
          try {
            final published = await _native.commitBatch(
              owner: scope.owner,
              epoch: scope.epoch,
              revision: snapshot.revision,
              generation: pinned.generation,
            );
            // Custody says how many entries the commit made live. Anything but the
            // set this run staged means a stage was lost on the way, and a pull
            // that published less must never be reported as ready.
            final staged = entries
                .where((e) => e.state == SeedSyncEntryState.provisioned)
                .length;
            if (published != staged) stopped = SeedSyncOutcome.unknownOutcome;
          } catch (_) {
            stopped = SeedSyncOutcome.unknownOutcome;
          }
        }
      }
      if (stopped != null) {
        // Whatever was staged belongs to a pull that will not be published.
        try {
          await _native.discardStage(scope.owner);
        } catch (_) {}
        final done = entries.map((e) => e.entryId).toSet();
        for (final e in pull) {
          if (!done.contains(e.entryId)) {
            entries.add(
              SeedSyncEntryResult(e.entryId, SeedSyncEntryState.notAttempted),
            );
          }
        }
        return SeedSyncResult(
          stopped,
          revision: stopped == SeedSyncOutcome.staleSnapshot ? null : revision,
          removed: removed,
          superseded: superseded,
          pendingPurge: pendingPurge,
          unprovisionable: unprovisionable,
          entries: entries,
        );
      }
      // 4. The whole set this run was served is published. A run that changed
      // nothing counts: the set is complete either way, and the tag must come
      // back after a pull that had nothing to do.
      final published =
          unprovisionable.isEmpty &&
          pendingPurge.isEmpty &&
          entries.every((e) => e.state == SeedSyncEntryState.provisioned);
      if (published) await _markReady(scope, pinned, deviceId);
    } on _Stop catch (s) {
      // A stop thrown outside the batch loop (a failed commit, a check that says
      // this run is no longer current) leaves a staged pull behind. Nothing was
      // visible, so dropping it costs nothing; keeping it would let a later run
      // commit a set this one never finished reading.
      try {
        await _native.discardStage(scope.owner);
      } catch (_) {}
      return SeedSyncResult(
        s.outcome,
        revision:
            s.outcome == SeedSyncOutcome.unknownOutcome ||
                s.outcome == SeedSyncOutcome.staleSnapshot
            ? null
            : revision,
        removed: removed,
        superseded: superseded,
        pendingPurge: pendingPurge,
        unprovisionable: unprovisionable,
        entries: entries,
      );
    }
    final clean =
        unprovisionable.isEmpty &&
        pendingPurge.isEmpty &&
        entries.every((e) => e.state == SeedSyncEntryState.provisioned);
    return SeedSyncResult(
      clean ? SeedSyncOutcome.synced : SeedSyncOutcome.partial,
      revision: revision,
      removed: removed,
      superseded: superseded,
      pendingPurge: pendingPurge,
      unprovisionable: unprovisionable,
      entries: entries,
    );
  }

  /// Tell the server this install published the whole set it was served, so it
  /// can answer "Works offline" for this key. Best effort by design: a failure
  /// costs the tag until the next completed publish, never the sync itself, and
  /// it must not turn a good run into a failed one.
  Future<void> _markReady(
    SeedSyncScope scope,
    SeedEnrollmentJournal pinned,
    String deviceId,
  ) async {
    try {
      final challenge = await _server(
        () => _api.readyBegin(keyId: pinned.keyId),
      );
      if (challenge.ownerId != scope.owner ||
          challenge.generation != pinned.generation ||
          challenge.deviceId != deviceId) {
        return;
      }
      await _check(scope, pinned);
      final proof = await _native.readyProof(
        owner: scope.owner,
        keyId: pinned.keyId,
        deviceId: challenge.deviceId,
        generation: pinned.generation,
        challenge: challenge.challenge,
        expiresAt: challenge.expiresAt,
      );
      await _check(scope, pinned);
      await _server(
        () => _api.readyFinish(challenge: challenge, signature: proof),
      );
    } catch (_) {
      // The tag waits for the next completed publish.
    }
  }

  Future<Object> _guarded(Future<Object> Function() f) async {
    try {
      return await f();
    } on _Stop catch (s) {
      return s;
    }
  }

  /// One signed batch. Returns null to continue or the outcome that stops the run.
  Future<SeedSyncOutcome?> _batch(
    SeedSyncScope scope,
    SeedEnrollmentJournal pinned,
    String deviceId,
    List<SeedSyncSnapshotEntry> want,
    List<SeedSyncEntryResult> out, {
    required int revision,
  }) async {
    String? handle;
    try {
      await _check(scope, pinned);
      SeedBatchStart start;
      try {
        start = await _native.begin(
          owner: scope.owner,
          deviceId: deviceId,
          generation: pinned.generation,
          epoch: scope.epoch,
          revision: revision,
          entries: [
            for (final e in want)
              SeedBatchEntry(
                e.entryId,
                e.seedVersion,
                e.algorithm,
                e.digits,
                e.period,
              ),
          ],
        );
      } on SeedSyncFailure catch (e) {
        // No handle id came back: it may still occupy a native slot until its
        // TTL. Never an erase reason, never retried here.
        return e.kind == SeedSyncFailureKind.unknownOutcome
            ? SeedSyncOutcome.unknownOutcome
            : SeedSyncOutcome.nativeUnavailable;
      } catch (_) {
        return SeedSyncOutcome.unknownOutcome;
      }
      handle = start.handleId;
      final challenge = await _server(
        () => _api.batchBegin(
          keyId: pinned.keyId,
          epoch: scope.epoch,
          ephemeralKey: start.ephemeralPublic,
          entries: [
            for (final e in want)
              (entryId: e.entryId, seedVersion: e.seedVersion),
          ],
        ),
      );
      if (challenge.ownerId != scope.owner ||
          challenge.deviceId != deviceId ||
          challenge.generation != pinned.generation) {
        throw _Stop(SeedSyncOutcome.challengeMismatch);
      }
      await _check(scope, pinned);
      try {
        await _native.bind(
          handle,
          challenge: challenge.challenge,
          expiresAt: challenge.expiresAt,
        );
      } catch (_) {
        throw _Stop(SeedSyncOutcome.unknownOutcome);
      }
      await _check(scope, pinned);
      String signature;
      try {
        signature = await _native.signBatch(handle);
      } catch (_) {
        throw _Stop(SeedSyncOutcome.unknownOutcome);
      }
      await _check(scope, pinned);
      final batch = await _server(
        () => _api.batchFinish(challenge: challenge, signature: signature),
      );
      // One stale row and nothing else is the server saying the snapshot moved
      // under this pull: it sealed nothing. Refresh the snapshot and retry.
      if (batch.results.length == 1 &&
          batch.results.single.status == SeedSyncResultStatus.stale) {
        return SeedSyncOutcome.staleSnapshot;
      }
      // The answer must cover exactly the requested set, with sealed metadata
      // equal to the snapshot's. Anything else is not this request's answer.
      final wantById = {for (final e in want) e.entryId: e};
      if (batch.results.length != want.length ||
          batch.results.any((r) => !wantById.containsKey(r.entryId))) {
        throw _Stop(SeedSyncOutcome.serverMalformed);
      }
      for (final r in batch.results) {
        final e = wantById[r.entryId]!;
        if (r.status == SeedSyncResultStatus.sealed &&
            (r.seedVersion != e.seedVersion ||
                r.algorithm != e.algorithm ||
                r.digits != e.digits ||
                r.period != e.period)) {
          throw _Stop(SeedSyncOutcome.serverMalformed);
        }
      }
      final byResult = {for (final r in batch.results) r.entryId: r};
      final sealed = <({String entryId, String nonce, String ciphertext})>[
        for (final e in want)
          if (byResult[e.entryId]!.status == SeedSyncResultStatus.sealed)
            (
              entryId: e.entryId,
              nonce: byResult[e.entryId]!.nonce!,
              ciphertext: byResult[e.entryId]!.ciphertext!,
            ),
      ];
      await _check(scope, pinned);
      if (sealed.isNotEmpty) {
        try {
          // One native call for the whole set: every entry decrypts, then
          // custody publishes all of them in one save or publishes nothing.
          await _native.openAll(
            handle,
            serverPublicKey: batch.serverPublicKey!,
            entries: sealed,
          );
        } on SeedSyncFailure catch (f) {
          // Native discards the handle and custody kept nothing, so none of this
          // batch is provisioned. Never a reason to erase.
          for (final e in sealed) {
            out.add(
              SeedSyncEntryResult(
                e.entryId,
                SeedSyncEntryState.failed,
                failure: f.kind,
              ),
            );
          }
          return f.kind == SeedSyncFailureKind.unknownOutcome
              ? SeedSyncOutcome.unknownOutcome
              : SeedSyncOutcome.nativeUnavailable;
        } catch (_) {
          for (final e in sealed) {
            out.add(
              SeedSyncEntryResult(
                e.entryId,
                SeedSyncEntryState.failed,
                failure: SeedSyncFailureKind.unknownOutcome,
              ),
            );
          }
          return SeedSyncOutcome.unknownOutcome;
        }
        for (final e in sealed) {
          out.add(
            SeedSyncEntryResult(
              e.entryId,
              SeedSyncEntryState.provisioned,
              serverStatus: SeedSyncResultStatus.sealed,
            ),
          );
        }
      }
      for (final e in want) {
        final r = byResult[e.entryId]!;
        if (r.status == SeedSyncResultStatus.sealed) continue;
        await _check(scope, pinned);
        try {
          await _native.skip(handle, e.entryId);
        } on SeedSyncFailure catch (f) {
          out.add(
            SeedSyncEntryResult(
              e.entryId,
              SeedSyncEntryState.failed,
              serverStatus: r.status,
              failure: f.kind,
            ),
          );
          return f.kind == SeedSyncFailureKind.unknownOutcome
              ? SeedSyncOutcome.unknownOutcome
              : SeedSyncOutcome.nativeUnavailable;
        }
        out.add(
          SeedSyncEntryResult(
            e.entryId,
            SeedSyncEntryState.skipped,
            serverStatus: r.status,
          ),
        );
      }
      return null;
    } on _Stop catch (s) {
      return s.outcome;
    } finally {
      if (handle != null) {
        try {
          await _native.finish(handle);
        } catch (_) {
          // Best-effort cleanup. The native handle expires on its own.
        }
      }
    }
  }
}
