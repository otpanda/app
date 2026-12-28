import 'dart:async';
import 'dart:convert';

import 'unassigned_context.dart';
import 'offline_totp/native_workspace_snapshot.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'browser_session_contract.dart';
import 'codes_frequency.dart';
import 'session_contract.dart';

class _BrowserReadTransport implements SessionTransport {
  final Future<SessionResponse> Function(String) read;
  final bool Function()? active;
  _BrowserReadTransport(BrowserSessionBridge bridge, [this.active])
    : read = bridge.read;
  _BrowserReadTransport.successor(
    SuccessorSnapshotReadBridge bridge,
    bool Function() current,
  ) : active = current,
      read = ((path) => bridge.readSuccessorSnapshot(path, current));
  @override
  Future<SessionResponse> getManagement(String path) => active?.call() == false
      ? Future.value(const SessionResponse(503, '{}'))
      : read(path);
  @override
  Future<void> close() async {}
}

/// One live read of the five endpoints, returned as a workspace snapshot.
///
/// The offline snapshot is what Codes are drawn from, and a bootstrap cannot
/// rebuild it: `BootstrapOwnedEntry` carries no label, account or service and
/// shared entries are dropped at parse time. This read carries all of it, so a
/// restore, a delete or a key added on another device reaches the snapshot
/// without waiting for the next admission (app#723). Null when the read fails,
/// when the workspace moved on, or when it answers for a different owner.
Future<NativeWorkspaceSnapshot?> readLiveWorkspaceSnapshot(
  BrowserSessionBridge bridge, {
  required int Function() clock,
  required String owner,
  required String install,
  required int epoch,
  required bool Function() stillCurrent,
}) async {
  var open = true;
  bool current() => open && stillCurrent();
  if (!current()) return null;
  final staged = CodeStore(_BrowserReadTransport(bridge, current));
  try {
    await staged
        .load(clock, includePrivateInbox: true)
        .timeout(const Duration(seconds: 8));
    if (!current() || staged.ownerId != owner) return null;
    final now = clock();
    if (bridge is SessionContinuityBridge) {
      staged.updateSessionExpiry(
        (bridge as SessionContinuityBridge).accessExpiresAt,
        now,
      );
    }
    return NativeWorkspaceSnapshot(
      ownerId: owner,
      installId: install,
      epoch: epoch,
      savedAtMs: now,
      entries: staged.entries,
      codes: staged.visibleCodes(now),
      sources: staged.sources,
      unassigned: staged.visibleUnassigned(now),
    );
  } catch (_) {
    // A failed or expired read must never replace the held snapshot.
    return null;
  } finally {
    open = false;
  }
}

/// No credentials or persistence. One bounded refresh reads five endpoints.
/// A view owns resume/background events and the visible-code clock.
class ReadWorkspaceController extends ChangeNotifier {
  final BrowserSessionBridge bridge;
  final int Function() clock;
  final Future<CachedCodesFrequency?> Function(String owner)?
  initialCodesFrequency;
  late CodeStore store = CodeStore(_BrowserReadTransport(bridge));
  bool loading = false, suspended = false, _disposed = false;
  String message = '';
  bool rateLimited = false, sessionEnded = false, hasLoaded = false;
  int publishedRevision = 0;
  List<UnassignedContext> contexts = const [];
  bool _transportLost = false, _readLost = false;
  bool get connectionLost => _transportLost || _readLost;
  int _readFailures = 0;
  Timer? _readRetryTimer, _readLossTimer;
  int _epoch = 0, _nextRefreshAt = 0;
  void Function()? _unsubscribeRealtime;

  /// The workspace scope and its count of entries dropped after a confirmed
  /// delete, read before a refresh so a read that began before one - or before
  /// the workspace was admitted again - can be discarded.
  ({int removals, String installId, int epoch})? Function()?
  captureWorkspaceStamp;

  /// Hands the freshly read list to the offline snapshot. Codes are drawn from
  /// that snapshot, so this is what makes one realtime hint cost one read
  /// instead of the controller reading here and the mount reading again
  /// (app#725).
  void Function(LiveWorkspaceRead read)? publishSnapshot;

  /// The per-area versions the held lists correspond to (app#725), or null when
  /// this device holds none - a cold start, a sign-in, or an api that does not
  /// answer the versions read. Null always means "read everything".
  WorkspaceAreaVersions? _areaVersions;

  /// Set by a resume or a socket connect, never by a code hint: codes turn over
  /// constantly and no version covers them, so a hint always reads them.
  bool _probeAreas = false;

  /// Told which areas moved on a probed read, so the parts of the workspace
  /// this controller does not read - the organization bootstrap - can refetch
  /// theirs. Returns the areas it refreshed successfully; an area it could not
  /// refresh keeps its old version, so the next probe asks for it again.
  Future<Set<String>> Function(Set<String> changed)? onAreasChanged;

  /// Test seam: the versions this device holds.
  WorkspaceAreaVersions? get areaVersions => _areaVersions;
  Timer? _hintTimer;
  bool _hintPending = false;

  /// A Settings round trip keeps the socket. [_awayDirty] records that a hint,
  /// a reconnect or a loss happened meanwhile, so returning knows whether the
  /// held view can still be trusted without a full re-read.
  bool _away = false, _awayDirty = false, _returnClean = false;
  bool mutationUpdating = false;
  int _mutationRevision = 0;
  ReadWorkspaceController({
    required this.bridge,
    this.initialCodesFrequency,
    int Function()? clock,
  }) : clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  // A Sources settings read stays separate from the suspended code workspace.
  // No socket or code/inbox reads are started by this view.
  List<PrivateSource>? _settingsSources;
  bool _sourcesUseWorkspace = true;
  List<PrivateSource> get settingsSources =>
      _settingsSources ?? (_sourcesUseWorkspace ? store.sources : const []);
  bool get sourcesLoaded =>
      _settingsSources != null || (_sourcesUseWorkspace && hasLoaded);
  bool sourcesLoading = false;
  String sourcesMessage = '';
  bool _sourcesActive = false, _sourcesAgain = false;
  int _sourcesEpoch = 0, _sourcesFailures = 0;
  Timer? _sourcesRetry;

  void showSources() {
    if (_disposed || _sourcesActive) return;
    _sourcesActive = true;
    unawaited(refreshSources());
  }

  void hideSources() {
    _sourcesActive = false;
    ++_sourcesEpoch;
    sourcesLoading = false;
    _sourcesAgain = false;
    _sourcesRetry?.cancel();
    _sourcesRetry = null;
  }

  Future<void> refreshSources() async {
    if (_disposed || !_sourcesActive || !signedIn) return;
    if (sourcesLoading) {
      _sourcesAgain = true;
      return;
    }
    _sourcesRetry?.cancel();
    _sourcesRetry = null;
    final epoch = ++_sourcesEpoch;
    sourcesLoading = true;
    sourcesMessage = '';
    _notify();
    bool current() => !_disposed && _sourcesActive && epoch == _sourcesEpoch;
    try {
      final response = await bridge.read('/v1/manage/sources');
      if (!current()) return;
      if (!signedIn) {
        clear();
        return;
      }
      if (response.status != 200) {
        throw ClientFailure(response.status, response.retryAfterSeconds);
      }
      final body = jsonDecode(response.body);
      final rows = body is Map<String, dynamic> ? body['sources'] : null;
      if (rows is! List || rows.length > 100) {
        throw const FormatException('Invalid sources');
      }
      final sources = rows
          .map((row) {
            if (row is! Map<String, dynamic>) {
              throw const FormatException('Invalid source');
            }
            return row;
          })
          .where((row) => row['revoked_at'] == null)
          .map(PrivateSource.fromJson)
          .toList();
      if (sources.map((source) => source.id).toSet().length != sources.length) {
        throw const FormatException('Duplicate source');
      }
      if (_sourcesAgain) return;
      _settingsSources = List.unmodifiable(sources);
      _sourcesFailures = 0;
    } catch (error) {
      if (!current()) return;
      if (error is ClientFailure && error.signedOut) {
        clear();
        sessionEnded = true;
        bridge.clear();
        _notify();
        return;
      }
      if (_sourcesAgain) return;
      sourcesMessage = error is ClientFailure && error.status == 429
          ? 'Too many requests. Sources will retry automatically.'
          : 'Could not load sources. Updates will retry automatically.';
      // Same failed-read backoff as the workspace: 15s, 30s, then 60s,
      // respecting Retry-After up to five minutes. Only while this view is active.
      _sourcesFailures++;
      final delay = 15000 * (1 << (_sourcesFailures - 1).clamp(0, 2));
      final header = error is ClientFailure
          ? (error.retryAfterSeconds ?? 0).clamp(0, 300) * 1000
          : 0;
      _sourcesRetry = Timer(
        Duration(milliseconds: header > delay ? header : delay),
        () {
          _sourcesRetry = null;
          if (current()) unawaited(refreshSources());
        },
      );
    } finally {
      if (current()) {
        sourcesLoading = false;
        _notify();
        if (_sourcesAgain) {
          _sourcesAgain = false;
          unawaited(refreshSources());
        }
      }
    }
  }

  /// Discard only the settings snapshot when the parent confirms a new identity.
  void resetSources() {
    hideSources();
    _sourcesUseWorkspace = false;
    _settingsSources = null;
    sourcesMessage = '';
    _sourcesFailures = 0;
  }

  String? _frequencyOwner;
  CodesFrequencyScope? _codesFrequencyScope;
  Object _codesFrequencyLoad = Object();
  Map<String, double>? _codesFrequency;
  bool _authenticatedFrequency = false, _sawFrequencyScope = false;
  Map<String, double>? _scopedFrequency;

  Map<String, double>? get codesFrequency =>
      _frequencyOwner != null && _frequencyOwner == store.ownerId
      ? _codesFrequency
      : null;
  Map<String, double>? get authenticatedCodesFrequency =>
      _authenticatedFrequency ? codesFrequency : null;

  Map<String, double>? get persistableCodesFrequency =>
      _codesFrequencyScope?.owner == store.ownerId ? _scopedFrequency : null;

  void _clearCodesFrequency() {
    _frequencyOwner = null;
    _codesFrequency = null;
    _authenticatedFrequency = false;
    _scopedFrequency = null;
  }

  CodesFrequencyScope? get codesFrequencyScope => _codesFrequencyScope;
  Object get codesFrequencyLoad => _codesFrequencyLoad;

  /// A normal suspension/reopen has no effect when this admitted tuple is
  /// unchanged. A different epoch/install/owner starts a new rank load.
  void setCodesFrequencyScope(CodesFrequencyScope? scope) {
    if (_disposed || _codesFrequencyScope == scope) return;
    final preserveBootstrapDisplay =
        !_sawFrequencyScope &&
        _codesFrequencyScope == null &&
        scope != null &&
        _frequencyOwner == scope.owner &&
        _authenticatedFrequency;
    _codesFrequencyScope = scope;
    _sawFrequencyScope |= scope != null;
    _codesFrequencyLoad = Object();
    _scopedFrequency = null;
    // A rank seen before the first local admission already orders this live
    // view. Keep it, including its unbound provenance: it may never be saved.
    if (_codesFrequency == null || preserveBootstrapDisplay) return;
    _clearCodesFrequency();
    _notify();
  }

  void _seedCachedFrequency(String owner, CachedCodesFrequency? cached) {
    if (_frequencyOwner != owner) _clearCodesFrequency();
    if (_codesFrequency == null &&
        cached != null &&
        cached.scope.owner == owner &&
        cached.scope == _codesFrequencyScope &&
        cached.current()) {
      _frequencyOwner = owner;
      _codesFrequency = Map.unmodifiable(cached.scores);
    }
  }

  /// One validated online ranking per Codes view/owner. Organization may
  /// refresh pins and tags afterward, but it cannot reorder this view again.
  void acceptAuthenticatedCodesFrequency(
    String owner,
    Object? ranking, {
    required CodesFrequencyScope? requestedScope,
    required Object requestedLoad,
  }) {
    if (_disposed ||
        initialCodesFrequency == null ||
        !signedIn ||
        store.ownerId != owner ||
        requestedScope != _codesFrequencyScope ||
        !identical(requestedLoad, _codesFrequencyLoad) ||
        (requestedScope != null && requestedScope.owner != owner) ||
        (_authenticatedFrequency &&
            (requestedScope == null || _scopedFrequency != null))) {
      return;
    }
    try {
      final parsed = parseCodesFrequency(ranking);
      if (!_authenticatedFrequency) {
        _frequencyOwner = owner;
        _codesFrequency = parsed;
        _authenticatedFrequency = true;
      }
      // A fresh exact response after bootstrap can seed the next view, but
      // must neither copy the detached display rank nor change its order.
      if (requestedScope != null) _scopedFrequency = parsed;
      _notify();
    } on FormatException {
      // A bad/auth-incomplete response must not replace the cached order.
    }
  }

  /// Cached ranks are scoped local projection data, even if the server has
  /// independently replaced the cached entry list.
  void withdrawCachedCodesFrequency() {
    if (_disposed || _authenticatedFrequency || _codesFrequency == null) return;
    _clearCodesFrequency();
    _notify();
  }

  /// Shared best-effort duplicate keys from the current owned TOTP snapshot.
  Set<(String?, String)> get importDuplicateKeys => {
    for (final e in store.entries)
      if (e.manage && e.totp) (e.issuer, e.account),
  };

  bool locallyHydrated = false;

  /// True while the last server read failed for lack of a connection and the
  /// list on screen comes from the copy saved on this device. The screen shows
  /// a small offline icon for it, never a banner or a different page.
  bool offlineView = false;

  // Settings only needs proof that the signed-in service is reachable. It
  // must not retry the whole Codes snapshot while the workspace is suspended.
  bool get settingsOfflineView => offlineView && !_settingsReconnected;
  bool _settingsReconnected = false, _foreground = true;
  Timer? _settingsProbeTimer;
  Object? _settingsProbeFlight;
  int _settingsProbeFailures = 0, _settingsProbeAt = 0;

  void setForeground(bool foreground) {
    _foreground = foreground;
    if (!foreground) {
      _cancelSettingsProbe(reset: false);
    } else {
      _scheduleSettingsProbe();
    }
  }

  void _cancelSettingsProbe({bool reset = true}) {
    _settingsProbeTimer?.cancel();
    _settingsProbeTimer = null;
    if (reset) {
      _settingsProbeFlight = null;
      _settingsProbeFailures = 0;
      _settingsProbeAt = 0;
      _settingsReconnected = false;
    }
  }

  bool get _canProbeSettings =>
      !_disposed &&
      _foreground &&
      suspended &&
      _away &&
      bridge.status == 'restored' &&
      !sessionEnded &&
      settingsOfflineView &&
      store.ownerId != null;

  void _scheduleSettingsProbe() {
    if (!_canProbeSettings ||
        _settingsProbeTimer != null ||
        _settingsProbeFlight != null) {
      return;
    }
    final due = _settingsProbeAt > _nextRefreshAt
        ? _settingsProbeAt
        : _nextRefreshAt;
    _settingsProbeTimer = Timer(
      Duration(milliseconds: (due - clock()).clamp(0, 2147483647)),
      () {
        _settingsProbeTimer = null;
        if (_canProbeSettings) unawaited(_probeSettings());
      },
    );
  }

  Future<void> _probeSettings() async {
    final owner = store.ownerId;
    final flight = _settingsProbeFlight = Object();
    bool current() =>
        identical(_settingsProbeFlight, flight) && store.ownerId == owner;
    int retryAfter = 0;
    try {
      final response = await bridge
          .read('/v1/manage/session')
          .timeout(const Duration(seconds: 15));
      if (!current()) return;
      if (response.status == 401 || !signedIn) {
        sessionEnded = true;
        _stopRealtime();
        bridge.clear();
        clear();
        return;
      }
      retryAfter = (response.retryAfterSeconds ?? 0).clamp(0, 300) * 1000;
      final data = response.status == 200 ? jsonDecode(response.body) : null;
      if (_foreground &&
          bridge.status == 'restored' &&
          data is Map<String, dynamic> &&
          data['ownerId'] == owner &&
          data['expiresAt'] is int &&
          (data['expiresAt'] as int) > clock()) {
        _settingsReconnected = true;
        _notify();
      }
    } catch (_) {
      // No authenticated, usable reply: keep Settings offline and back off.
    } finally {
      if (current()) {
        _settingsProbeFlight = null;
        if (!_settingsReconnected) {
          final delay = 15000 * (1 << _settingsProbeFailures.clamp(0, 2));
          _settingsProbeFailures++;
          _settingsProbeAt =
              clock() + (retryAfter > delay ? retryAfter : delay);
          _scheduleSettingsProbe();
        }
      }
    }
  }

  /// Hydrates only after an explicit successful owner/install/epoch unlock.
  /// Never changes bridge/session state or replays pending mutations.
  void hydrateUnlocked(
    NativeWorkspaceSnapshot snapshot, {
    required String owner,
    required String install,
    required int epoch,
    CachedCodesFrequency? cachedCodesFrequency,
  }) {
    if (_disposed ||
        !signedIn ||
        snapshot.ownerId != owner ||
        snapshot.installId != install ||
        snapshot.epoch != epoch ||
        (store.ownerId != null && store.ownerId != owner)) {
      throw StateError('Workspace unlock scope mismatch');
    }
    // A server read already in flight keeps going and replaces this view when
    // it lands; only an idle controller moves to a new epoch.
    if (!loading) ++_epoch;
    contexts = const [];
    store.hydrateLocalView(
      owner: owner,
      entries: snapshot.entries,
      codes: snapshot.activeCodes(clock()),
      sources: snapshot.sources,
      unassigned: snapshot.activeUnassigned(clock()),
    );
    _continuityAccessExpired = false;
    _seedCachedFrequency(owner, cachedCodesFrequency);
    locallyHydrated = true;
    hasLoaded = true;
    publishedRevision++;
    _notify();
  }

  /// Drop only the saved local view. An authenticated refresh may already be
  /// in flight, or may have replaced it, and must not be cancelled or cleared.
  void withdrawLocalHydration() {
    if (_disposed || !locallyHydrated) return;
    locallyHydrated = false;
    hasLoaded = false;
    offlineView = false;
    contexts = const [];
    // Keep the existing owner identity, not the local rows. Consumers use it
    // to distinguish withdrawal from an account change or sign-out.
    store.clear(keepOwner: true);
    _continuityAccessExpired = false;
    if (!_authenticatedFrequency) _clearCodesFrequency();
    _cancelSettingsProbe();
    publishedRevision++;
    _notify();
  }

  bool get signedIn =>
      !sessionEnded &&
      ['restored', 'session-paused', 'restoring'].contains(bridge.status);
  bool get canRefresh =>
      !loading && !suspended && signedIn && clock() >= _nextRefreshAt;
  int get refreshWaitMs => (_nextRefreshAt - clock()).clamp(0, 60000);

  /// Subscribes to content-free realtime hints while signed in and visible.
  /// Idempotent. A hint only asks for the ordinary refresh, so every existing
  /// rule (refresh gate, epoch guard, 401 handling) still applies.
  void _ensureRealtime() {
    if (_unsubscribeRealtime != null || _disposed || suspended || !signedIn) {
      return;
    }
    if (bridge is! RealtimeBridge) return;
    _unsubscribeRealtime = (bridge as RealtimeBridge).realtimeSubscribe(
      _onHint,
    );
  }

  void _stopRealtime() {
    _transportLost = false;
    final stop = _unsubscribeRealtime;
    _unsubscribeRealtime = null;
    _hintTimer?.cancel();
    _hintTimer = null;
    _hintPending = false;
    stop?.call();
  }

  void _onHint(String reason) {
    if (_disposed || !signedIn) return;
    if (suspended) {
      if (_away) _awayDirty = true;
      if (reason == 'connection-lost' && _settingsReconnected) {
        _settingsReconnected = false;
        _settingsProbeAt = clock() + 15000;
        _settingsProbeFailures = 0;
        _scheduleSettingsProbe();
        _notify();
      }
      if (reason == 'connection-restored' || reason == 'connect') {
        _scheduleSettingsProbe();
      }
      return;
    }
    if (reason == 'connection-lost' || reason == 'connection-restored') {
      _transportLost = reason == 'connection-lost';
      _notify();
      return;
    }
    if (reason != 'connect' && reason != 'changed') return;
    // A fresh socket is the resume case: ask which areas moved before reading.
    if (reason == 'connect') _probeAreas = true;
    _hintPending = true;
    _drainHint();
  }

  /// One trailing refresh: runs now if the gate is open, otherwise once when
  /// it opens. Many hints collapse into one request.
  void _drainHint() {
    if (!_hintPending || _disposed) return;
    if (suspended || !signedIn) {
      _hintPending = false;
      return;
    }
    if (loading) return; // refresh() drains again when it finishes
    final wait = _nextRefreshAt - clock();
    if (wait <= 0) {
      _hintPending = false;
      refresh();
    } else {
      _hintTimer ??= Timer(Duration(milliseconds: wait), () {
        _hintTimer = null;
        _drainHint();
      });
    }
  }

  void _cancelReadRetry({bool reset = true}) {
    _readRetryTimer?.cancel();
    _readRetryTimer = null;
    _readLossTimer?.cancel();
    _readLossTimer = null;
    if (reset) {
      _readFailures = 0;
      _readLost = false;
    }
  }

  void _retryFailedRead([int? retryAfterSeconds]) {
    if (_disposed || suspended || !signedIn) return;
    _readFailures++;
    final delay = (15000 * (1 << (_readFailures - 1).clamp(0, 2))).clamp(
      15000,
      60000,
    );
    final headerDelay = retryAfterSeconds == null
        ? 0
        : retryAfterSeconds.clamp(0, 300) * 1000;
    final next = clock() + (headerDelay > delay ? headerDelay : delay);
    if (_nextRefreshAt < next) _nextRefreshAt = next;
    _readLossTimer ??= Timer(const Duration(seconds: 120), () {
      _readLossTimer = null;
      if (_disposed || suspended || !signedIn || _readFailures == 0) return;
      _readLost = true;
      _notify();
    });
    _readRetryTimer?.cancel();
    _readRetryTimer = Timer(
      Duration(milliseconds: (_nextRefreshAt - clock()).clamp(0, 2147483647)),
      () {
        _readRetryTimer = null;
        if (_disposed || suspended || !signedIn) return;
        refresh();
      },
    );
  }

  // Server-confirmed entry edits not yet seen in a read that started after them.
  // A read already in flight can still return the old label; the edit is laid
  // over it so the list never goes back.
  final Map<String, ({String? service, String? account})> _confirmed = {};
  final Set<String> _confirmedRemovals = {};
  int _confirmedCount = 0;

  /// The server confirmed this rename and/or account change: show it now.
  /// No request is made here. A normal refresh still follows and reconciles.
  void applyEntryEdit(String id, {String? service, String? account}) {
    if (_disposed || !hasLoaded) return;
    final prior = _confirmed[id];
    _confirmed[id] = (
      service: service ?? prior?.service,
      account: account ?? prior?.account,
    );
    _confirmedCount++;
    store.replaceEntry(id, service: service, account: account);
    publishedRevision++;
    _notify(entryLabelsOnly: true);
  }

  /// Show a confirmed removal now, even while reads are throttled or in flight.
  void applyEntryRemoval(String id) {
    if (_disposed || !hasLoaded) return;
    _confirmed.remove(id);
    _confirmedRemovals.add(id);
    _confirmedCount++;
    store.removeEntry(id);
    publishedRevision++;
    _notify();
  }

  /// Explicit local mutation invalidation, coalesced behind the existing gate.
  ///
  /// [confirmed] is for a change the server has already confirmed - a restore, a
  /// delete that took effect. The 15 s window exists to keep speculative reads
  /// from piling up, and it must not swallow the one read that a confirmed change
  /// needs: a restore followed seconds after the delete's read used to be dropped
  /// here, so Codes kept the old list until the next resume (app#723).
  void refreshAfterMutation({bool showUpdating = false, bool confirmed = false}) {
    if (_disposed || !signedIn) return;
    if (confirmed) _nextRefreshAt = 0;
    if (suspended) {
      // A change made while Settings is open (an import): the return must read.
      if (_away) _awayDirty = true;
      return;
    }
    if (showUpdating) {
      _mutationRevision++;
      mutationUpdating = true;
      _notify();
    }
    _hintPending = true;
    _drainHint();
  }

  bool _clockOnlyNotification = false;
  bool _entryLabelsOnlyNotification = false;
  bool _continuityAccessExpired = false;

  /// True only while dispatching an ordinary clock tick. The clock still
  /// repaints time-sensitive UI; it provides no new native readiness evidence.
  bool get clockOnlyNotification => _clockOnlyNotification;

  /// True only while publishing an immediate confirmed service/account edit.
  /// Refreshes, removals and lifecycle changes still send general notices.
  bool get entryLabelsOnlyNotification => _entryLabelsOnlyNotification;

  void _notify({bool clockOnly = false, bool entryLabelsOnly = false}) {
    if (_disposed) return;
    final previousClock = _clockOnlyNotification;
    final previousLabels = _entryLabelsOnlyNotification;
    _clockOnlyNotification = clockOnly;
    _entryLabelsOnlyNotification = entryLabelsOnly;
    try {
      notifyListeners();
    } finally {
      _clockOnlyNotification = previousClock;
      _entryLabelsOnlyNotification = previousLabels;
    }
  }

  /// After a Settings round trip: the socket stayed up and no hint, reconnect
  /// or failure came meanwhile, so the held view is current and nothing is
  /// re-read. Anything else reads as before.
  Future<void> refreshAfterReturn() async {
    final clean = _returnClean;
    _returnClean = false;
    if (clean && !suspended) return;
    if (canRefresh) {
      await refresh(probeAreas: true);
    } else if (!_disposed && !suspended && signedIn) {
      // Inside the refresh gate: read once when it opens instead of dropping it.
      _hintPending = true;
      _drainHint();
    }
  }

  /// Keep the same suspended Codes view through the final native proof,
  /// including a leave-and-reenter while that proof is in flight.
  bool Function() captureSuspendedSnapshotLease() {
    final viewEpoch = _epoch;
    return () => !_disposed && _epoch == viewEpoch && suspended && signedIn;
  }

  /// A manual native re-enrollment can create a new local scope while Codes
  /// is suspended in Settings. Stage one fresh authenticated snapshot for
  /// that scope without changing the Codes projection, refresh gate or hints.
  Future<NativeWorkspaceSnapshot?> readSuspendedSuccessorSnapshot({
    required String owner,
    required String install,
    required int epoch,
    required bool Function() stillCurrent,
  }) async {
    var open = true;
    final viewCurrent = captureSuspendedSnapshotLease();
    bool current() => open && viewCurrent() && stillCurrent();
    final Object capability = bridge;
    if (capability is! SuccessorSnapshotReadBridge || !current()) return null;
    final staged = CodeStore(
      _BrowserReadTransport.successor(capability, current),
    );
    try {
      await staged
          .load(clock, includePrivateInbox: true)
          .timeout(const Duration(seconds: 8));
      if (!current() || staged.ownerId != owner) return null;
      final now = clock();
      if (bridge is SessionContinuityBridge) {
        staged.updateSessionExpiry(
          (bridge as SessionContinuityBridge).accessExpiresAt,
          now,
        );
      }
      return NativeWorkspaceSnapshot(
        ownerId: owner,
        installId: install,
        epoch: epoch,
        savedAtMs: now,
        entries: staged.entries,
        codes: staged.visibleCodes(now),
        sources: staged.sources,
        unassigned: staged.visibleUnassigned(now),
      );
    } catch (_) {
      // A failed or expired read cannot publish an empty or inherited view.
      return null;
    } finally {
      open = false;
    }
  }

  /// Tells the rest of the workspace which areas moved. Never throws into the
  /// refresh, and an area whose handler failed is reported as not refreshed.
  Future<Set<String>> _reportAreas(Set<String> changed) async {
    final report = onAreasChanged;
    if (report == null) return const <String>{};
    try {
      return await report(changed);
    } catch (_) {
      return const <String>{};
    }
  }

  /// Asks the api which areas moved since the versions this device holds.
  ///
  /// Null - read everything - whenever the answer cannot be trusted: a bridge
  /// without the read (the extension), no versions held, a non-200, a body this
  /// client does not understand, or a thrown failure. Correctness never depends
  /// on this endpoint existing.
  Future<({WorkspaceAreaVersions versions, Set<String> changed})?>
  _readChangedAreas() async {
    // A device that holds nothing sends zeros: the api answers every area as
    // changed and carries the current versions, so the first probe both reads
    // everything and learns the baseline.
    final held =
        _areaVersions ??
        (entries: 0, organization: 0, sources: 0, account: 0);
    final capability = bridge;
    if (capability is! WorkspaceVersionsBridge) return null;
    final versions = capability as WorkspaceVersionsBridge;
    try {
      final response = await versions.readVersions(held);
      if (response.status != 200) return null;
      return parseWorkspaceVersions(response.body);
    } catch (_) {
      return null;
    }
  }

  /// Hands this read to the offline snapshot, unless the caller has no use for
  /// it. Never throws into the refresh.
  void _publishSnapshot(
    CodeStore staged,
    ({int removals, String installId, int epoch})? stamp,
  ) {
    final publish = publishSnapshot;
    if (publish == null || stamp == null || !signedIn) return;
    final owner = staged.ownerId;
    if (owner == null) return;
    try {
      final now = clock();
      publish((
        ownerId: owner,
        installId: stamp.installId,
        epoch: stamp.epoch,
        savedAtMs: now,
        entries: staged.entries,
        codes: staged.visibleCodes(now),
        sources: staged.sources,
        unassigned: staged.visibleUnassigned(now),
        removals: stamp.removals,
      ));
    } catch (_) {
      // A read that cannot be handed over changes nothing here.
    }
  }

  /// [probeAreas] asks the api which areas moved before reading, so a resume or
  /// a reconnect reads only what changed. A code hint never probes: codes turn
  /// over constantly and no version covers them.
  Future<void> refresh({bool probeAreas = false}) async {
    if (!canRefresh || _disposed) return;
    _readRetryTimer?.cancel();
    _readRetryTimer = null;
    final mutationRevision = _mutationRevision;
    final probe = probeAreas || _probeAreas;
    _probeAreas = false;
    final epoch = ++_epoch;
    _nextRefreshAt = clock() + 15000;
    loading = true;
    message = '';
    rateLimited = false;
    final confirmedAtStart = _confirmedCount;
    final staged = CodeStore(
      _BrowserReadTransport(bridge, () => !_disposed && epoch == _epoch),
    );
    final stamp = captureWorkspaceStamp?.call();
    // What this device holds, for the areas the probe says did not move.
    final heldEntries = List<ManagedEntry>.of(store.entries);
    final heldSources = List<PrivateSource>.of(store.sources);
    final probed = probe ? await _readChangedAreas() : null;
    if (_disposed || epoch != _epoch) return;
    final skipEntries =
        probed != null && !probed.changed.contains('entries');
    final skipSources =
        probed != null && !probed.changed.contains('sources');
    _notify();
    try {
      await staged.load(
        clock,
        includePrivateInbox: true,
        heldEntries: skipEntries ? heldEntries : null,
        heldSources: skipSources ? heldSources : null,
      );
      if (_disposed || epoch != _epoch) return;
      _publishSnapshot(staged, stamp);
      if (probed != null) {
        // The versions the answer carried describe the state this read was made
        // against, and the read happened after it, so the held lists are at
        // least that new. A change landing in between is caught next time by
        // the version moving again.
        //
        // Only the areas this read actually brought up to date advance. The
        // organization area advances when its own refetch succeeded; the
        // account area is not read here at all, so it never advances and every
        // probe reports it as changed until something reads it.
        final confirmed = probed.changed.isEmpty
            ? const <String>{}
            : await _reportAreas(probed.changed);
        if (_disposed || epoch != _epoch) return;
        final previous = _areaVersions;
        _areaVersions = (
          entries: probed.versions.entries,
          organization: !probed.changed.contains('organization') ||
                  confirmed.contains('organization')
              ? probed.versions.organization
              : previous?.organization ?? 0,
          sources: probed.versions.sources,
          account: previous?.account ?? 0,
        );
      }
      List<UnassignedContext> reviews = const [];
      try {
        final response = await bridge.read('/v1/manage/unassigned-context');
        if (response.status == 401) throw const ClientFailure(401);
        if (response.status == 200) {
          final rows =
              (jsonDecode(response.body) as Map<String, dynamic>)['contexts'];
          if (rows is! List || rows.length > 200) {
            throw const FormatException('Invalid context list');
          }
          reviews = rows
              .map((v) => UnassignedContext.fromJson(v as Map<String, dynamic>))
              .toList();
        }
      } on ClientFailure {
        rethrow;
      } catch (_) {
        /* Optional context never blocks usable codes. No raw fallback. */
      }
      if (_disposed || epoch != _epoch) return;
      final nextOwner = staged.ownerId;
      CachedCodesFrequency? cachedFrequency;
      final initialFrequency = initialCodesFrequency;
      if (signedIn &&
          nextOwner != null &&
          initialFrequency != null &&
          (_frequencyOwner != nextOwner || _codesFrequency == null) &&
          (!hasLoaded || store.ownerId != nextOwner)) {
        try {
          cachedFrequency = await initialFrequency(nextOwner)
              .timeout(const Duration(seconds: 2));
        } catch (_) {
          // A ranking cache failure must not fail the authenticated Codes read.
        }
      }
      if (_disposed || epoch != _epoch) return;
      if (!signedIn) {
        _clearCodesFrequency();
        store.clear();
      } else {
        if (bridge is SessionContinuityBridge) {
          staged.updateSessionExpiry(
            (bridge as SessionContinuityBridge).accessExpiresAt,
            clock(),
          );
        }
        // A read that began after the last confirmed edit already carries it.
        // An older one may predate it, so the edits are laid over it.
        if (confirmedAtStart == _confirmedCount) {
          _confirmed.clear();
          _confirmedRemovals.clear();
        } else {
          _confirmed.forEach(
            (id, v) =>
                staged.replaceEntry(id, service: v.service, account: v.account),
          );
        }
        for (final id in _confirmedRemovals) {
          staged.removeEntry(id);
        }
        contexts = List.unmodifiable(reviews);
        if (nextOwner == null) {
          _clearCodesFrequency();
        } else {
          _seedCachedFrequency(nextOwner, cachedFrequency);
        }
        store = staged;
        _continuityAccessExpired = false;
        locallyHydrated = false;
        offlineView = false;
        publishedRevision++;
        hasLoaded = true;
        _sourcesUseWorkspace = true;
        _cancelReadRetry();
      }
    } on ClientFailure catch (error) {
      if (_disposed || epoch != _epoch) return;
      if (error.signedOut) {
        _clearCodesFrequency();
        store.clear();
        contexts = const [];
        hasLoaded = false;
        sessionEnded = true;
        _stopRealtime();
        _cancelReadRetry();
        bridge.clear();
      }
      rateLimited = error.status == 429;
      if (rateLimited) _nextRefreshAt = clock() + 60000;
      message = error.toString();
      offlineView =
          hasLoaded &&
          (error.status == null || error.status == 0 || error.status == 503);
      if (!error.signedOut) _retryFailedRead(error.retryAfterSeconds);
    } catch (_) {
      if (_disposed || epoch != _epoch) return;
      message =
          'Waiting for your connection. Updates will retry automatically.';
      offlineView = hasLoaded;
      _retryFailedRead();
    } finally {
      if (!_disposed && epoch == _epoch) {
        loading = false;
        if (mutationRevision == _mutationRevision) mutationUpdating = false;
        _notify();
        _drainHint();
      }
    }
  }

  void tick() {
    if (_disposed || suspended) return;
    final now = clock();
    var continuityChanged = false;
    if (bridge is SessionContinuityBridge) {
      store.updateSessionExpiry(
        (bridge as SessionContinuityBridge).accessExpiresAt,
        now,
      );
      // Expired access hides records through CodeStore's clock, but is not
      // proof that the separate refresh session has ended. The transition
      // in either direction is meaningful; staying expired is a paint tick.
      final expired = store.sessionExpired(now);
      continuityChanged = expired != _continuityAccessExpired;
      _continuityAccessExpired = expired;
      if (expired) {
        _notify(clockOnly: !continuityChanged);
        return;
      }
    }
    final ended = store.sessionExpired(now);
    if (ended) {
      sessionEnded = true;
      _stopRealtime();
      bridge.clear();
      clear();
      message = 'Your session ended. Sign in again.';
    }
    _ensureRealtime();
    _notify(clockOnly: !ended && !continuityChanged);
  }

  void clear() {
    _cancelSettingsProbe();
    // The versions describe the lists this device holds, and clear() drops them.
    // Keeping the versions across a sign-out and back in would make the next
    // probe answer "unchanged" for an account whose lists are now empty here,
    // and the empty store would be published over the real one (app#725
    // review).
    _areaVersions = null;
    _probeAreas = false;
    _away = false;
    _awayDirty = false;
    _returnClean = false;
    resetSources();
    mutationUpdating = false;
    ++_epoch;
    loading = false;
    hasLoaded = false;
    locallyHydrated = false;
    offlineView = false;
    _transportLost = false;
    _confirmed.clear();
    _confirmedRemovals.clear();
    _cancelReadRetry();
    _codesFrequencyLoad = Object();
    _sawFrequencyScope = _codesFrequencyScope != null;
    _clearCodesFrequency();
    store.clear();
    _continuityAccessExpired = false;
    contexts = const [];
    _notify();
  }

  void suspend({bool preserve = false}) {
    final failing = _readFailures > 0 || _readLost;
    suspended = true;
    _cancelReadRetry();
    if (preserve) {
      _hintTimer?.cancel();
      _hintTimer = null;
      _hintPending = false;
      _away = true;
      _awayDirty =
          _awayDirty || failing || loading || _transportLost || !hasLoaded;
      _transportLost = false;
      ++_epoch;
      loading = false;
      _scheduleSettingsProbe();
      _notify();
    } else {
      _stopRealtime();
      clear();
    }
  }

  void resetSession() {
    clear();
    sessionEnded = false;
    suspended = false;
    message = '';
    _nextRefreshAt = 0;
  }

  void resume() {
    _cancelSettingsProbe();
    hideSources();
    _settingsSources = null;
    if (_disposed) return;
    suspended = false;
    _returnClean =
        _away &&
        !_awayDirty &&
        hasLoaded &&
        signedIn &&
        _unsubscribeRealtime != null &&
        !_transportLost;
    _away = false;
    _awayDirty = false;
    if (bridge is SessionContinuityBridge) {
      store.updateSessionExpiry(
        (bridge as SessionContinuityBridge).accessExpiresAt,
        clock(),
      );
    }
    if (!signedIn) clear();
    _ensureRealtime();
    if (mutationUpdating) {
      _hintPending = true;
      _drainHint();
    }
    _notify();
  }

  bool canCopyAssigned(ReceivedCode code) =>
      !suspended && signedIn && store.visibleCodes(clock()).contains(code);
  bool canCopyPrivate(UnassignedCode code) =>
      !suspended && signedIn && store.visibleUnassigned(clock()).contains(code);

  Future<void> copyAssigned(ReceivedCode code) async {
    if (canCopyAssigned(code)) {
      await Clipboard.setData(ClipboardData(text: code.value));
    }
  }

  Future<void> copyPrivate(UnassignedCode code) async {
    if (canCopyPrivate(code)) {
      await Clipboard.setData(ClipboardData(text: code.value));
    }
  }

  @override
  void dispose() {
    _cancelSettingsProbe();
    hideSources();
    _stopRealtime();
    _cancelReadRetry();
    _disposed = true;
    ++_epoch;
    store.clear();
    super.dispose();
  }
}
