import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'browser_session_contract.dart';
import 'session_contract.dart';
import 'totp_batch_contract.dart';

/// Owns only memory-held generated codes. The workspace owns session and entry
/// authorization. All network work is initiated by a visible selection or an
/// expiring horizon, never a per-entry polling loop.
/// Keeps the generated-code controller alive while the codes view is not on
/// screen (Settings), so coming back shows held codes at once.
class MainPageBatchSlot {
  MainPageBatchController? controller;
  void dispose() {
    controller?.dispose();
    controller = null;
  }
}

class MainPageBatchController extends ChangeNotifier {
  MainPageBatchController({
    required this.bridge,
    required this.policy,
    required this.active,
    int Function()? wallMilliseconds,
    int Function()? monotonicMilliseconds,
  }) {
    _wall = wallMilliseconds ?? () => DateTime.now().millisecondsSinceEpoch;
    _mono = monotonicMilliseconds ?? () => _clock.elapsedMilliseconds;
    if (policy.maxEntries < 1 ||
        policy.maxEntries > 49 ||
        policy.maxTotalCodes < policy.maxEntries) {
      throw ArgumentError('Invalid batch policy');
    }
    _wallStart = _wall() - _mono();
    store = BatchCodeStore(monotonicMilliseconds: () => _mono());
  }
  final TotpBatchBridge bridge;
  final BatchPolicy policy;
  bool Function() active;

  /// Account the held codes belong to, so a rebuilt view of the same account
  /// is told apart from an owner switch.
  String? owner;
  late int Function() _wall, _mono;
  late int _wallStart;
  bool _foreground = true;

  /// Clock safety only: a wall/monotonic sleep or NTP divergence still drops
  /// held codes and re-anchors. Shared by fetch scheduling and display reads.
  bool get _clockOk {
    final difference = (_wall() - _wallStart - _mono()).abs();
    if (difference > 2000) {
      invalidate(notify: false, clockReset: true);
      _wallStart = _wall() - _mono();
      return false;
    }
    return true;
  }

  /// Network scheduling stays foreground-only.
  bool get _safe => _clockOk && _foreground && active();

  /// Display reads stay live while backgrounded: held codes expire on their
  /// own clock, and identity loss clears them through [invalidate] and the
  /// session checks inside [active]. The clipboard action stays foreground
  /// only; see [copy].
  bool get _readable => _clockOk && active();

  /// Backgrounding keeps still-valid held codes: their clock-checked expiry
  /// and the wall/monotonic skew guard above still apply, and tick/refresh
  /// stay gated while hidden. Identity loss (sign-out, owner switch, session
  /// expiry, revocation) still goes through [invalidate]. Resuming re-renders
  /// at once from the retained store, so codes that expired while hidden are
  /// replaced by their placeholders before any renewal lands.
  void foreground(bool value) {
    if (_foreground == value) return;
    _foreground = value;
    if (value) _notify();
  }

  final Stopwatch _clock = Stopwatch()..start();
  late final BatchCodeStore store;
  List<String> _ids = [];
  bool busy = false, _disposed = false;
  int _generation = 0, _retryAt = 0;

  /// Entries on screen right now, nearest first in [_ids]. Null means every
  /// selected entry counts as on screen. Only on-screen entries start a
  /// request; entries just past the viewport only fill spare room in one.
  Set<String>? _onScreen;

  /// Per-entry spacing so an entry whose coverage is short is never requested
  /// in a hot loop, and a rolling request count that keeps well inside the
  /// server's per-minute rate limit.
  static const _entryGapMs = 3000, _rateWindowMs = 60000, _rateBudget = 20;
  final _eligibleAt = <String, int>{};
  final _requestStamps = <int>[];
  bool _eligible(String id) =>
      needsRenewal(id) && _mono() >= (_eligibleAt[id] ?? 0);

  /// How long an entry waits before it may be requested again: until its
  /// coverage is nearly spent (or its warm-up window opens), never under the
  /// minimum gap, never over fifteen seconds.
  int _gapAfter(String id) {
    if (!store.hasCoverage(id)) return _entryGapMs;
    if (_wantsWarm(id)) return _entryGapMs;
    var gap = (store.entryCoverageRemainingMs(id) - 1000).clamp(
      _entryGapMs,
      15000,
    );
    final c = store.current(id);
    if (c != null && !store.hasNextCode(id)) {
      final w = c.remainingMs - _warmHorizonMs;
      if (w > 0) gap = gap.clamp(_entryGapMs, w.clamp(_entryGapMs, 15000));
    }
    return gap;
  }

  bool _visible(String id) => _onScreen == null || _onScreen!.contains(id);
  String? error;
  void _notify() {
    if (!_disposed) notifyListeners();
  }

  bool needsEntry(String id) =>
      (!store.omitted.containsKey(id) || store.omissionRetryDue(id)) &&
      !store.hasCoverage(id);

  /// Warm-up attempts per entry and period (key: id/periodStart), so one
  /// entry, or a long-period one, never spends another entry's quota, and a
  /// new period or generation starts at zero.
  final _warmAttempts = <String, int>{};
  final _futureFallback = <String>{};
  static const _warmHorizonMs = 15000;
  String? _warmKey(String id) {
    final c = store.current(id);
    return c == null ? null : '$id/${c.periodStartMs}';
  }

  /// Within the final fifteen seconds, current-only coverage gets a bounded
  /// early renewal attempt so a next code can already be held at the boundary.
  /// At most two warm attempts per entry/period, with global request spacing.
  bool _wantsWarm(String id) {
    if (!store.hasCoverage(id) || store.hasNextCode(id)) return false;
    final c = store.current(id);
    if (c == null || c.remainingMs > _warmHorizonMs) return false;
    return (_warmAttempts['$id/${c.periodStartMs}'] ?? 0) < 2;
  }

  bool needsRenewal(String id) =>
      needsEntry(id) ||
      (store.hasCoverage(id) &&
          (store.entryCoverageRemainingMs(id) <= 15000 || _wantsWarm(id)));

  void select(List<String> ids, {Set<String>? onScreen}) {
    final next = ids.toSet().toList();
    final screen = onScreen == null ? null : Set.of(onScreen);
    if (listEquals(next, _ids) && setEquals(screen, _onScreen)) return;
    _ids = next;
    _onScreen = screen;
    _warmAttempts.clear();
    if (next.isNotEmpty) {
      refresh();
    } else {
      _notify();
    }
  }

  /// Reconcile an authenticated workspace refresh without blanking still-valid
  /// generated codes. The caller separately invalidates on owner/session loss.
  Set<String> _authorized = {};
  void retainAuthorized(Set<String> ids, {Set<String> changed = const {}}) {
    final removed = _authorized.difference(ids);
    _authorized = Set.of(ids);
    if (removed.isEmpty && changed.isEmpty) return;
    _generation++;
    busy = false;
    store.retainAuthorized(ids.difference(changed));
    _ids = _ids.where(ids.contains).toList();
    _warmAttempts.removeWhere(
      (key, _) => !ids.any((id) => key.startsWith('$id/')),
    );
  }

  void invalidate({bool notify = true, bool clockReset = false}) {
    _generation++;
    _onScreen = null;
    _warmAttempts.clear();
    _futureFallback.clear();
    if (clockReset) {
      // The rate gates measure on the monotonic clock, which a sleep or an
      // NTP jump just proved unreliable: a stale gate would keep the
      // re-selected entries waiting after the resume (#502). Revision,
      // owner and identity invalidates keep them - their backoff must
      // survive.
      _eligibleAt.clear();
      _requestStamps.clear();
      _retryAt = 0;
    }
    _ids = [];
    _authorized = {};
    store.clear();
    busy = false;
    error = null;
    debugPrint(
      clockReset
          ? 'otpanda: code batch invalidated by clock skew, reloading from scratch'
          : 'otpanda: code batch invalidated, reloading from scratch',
    );
    if (notify) _notify();
  }

  void tick() {
    if (_safe && _ids.isNotEmpty && !busy) refresh();
    _notify();
  }

  Future<void> refresh() async {
    if (!_safe || busy || _ids.isEmpty || _disposed || _mono() < _retryAt) {
      return;
    }
    final now = _mono();
    _requestStamps.removeWhere((t) => now - t >= _rateWindowMs || t > now);
    if (_requestStamps.length >= _rateBudget) return;
    final order = {for (var i = 0; i < _ids.length; i++) _ids[i]: i};
    final primary = _ids.where((id) => _visible(id) && _eligible(id)).toList();
    if (primary.isEmpty) return;
    primary.sort((a, b) {
      final left = store.entryCoverageRemainingMs(a),
          right = store.entryCoverageRemainingMs(b);
      final expiry = left.compareTo(right);
      return expiry != 0 ? expiry : order[a]!.compareTo(order[b]!);
    });
    final selected = primary.take(policy.maxEntries).toList();
    // Spare room goes to the next entries in display order, so the ones that
    // scroll into view next are already loaded.
    if (selected.length < policy.maxEntries) {
      final chosen = selected.toSet();
      for (final id in _ids) {
        if (selected.length >= policy.maxEntries) break;
        if (!chosen.contains(id) && _eligible(id)) selected.add(id);
      }
    }
    _requestStamps.add(now);
    for (final id in selected) {
      _eligibleAt[id] = now + _entryGapMs;
    }
    for (final id in selected) {
      if (_wantsWarm(id)) {
        final k = _warmKey(id);
        if (k != null) _warmAttempts[k] = (_warmAttempts[k] ?? 0) + 1;
      }
    }
    if (_warmAttempts.length > 128) _warmAttempts.clear();
    final generation = _generation;
    var attemptedFuture = false;
    busy = true;
    _notify();
    try {
      final from =
          bridge is FutureTotpBatchBridge &&
              !selected.any(_futureFallback.contains)
          ? store.futureStartSeconds(selected.toSet())
          : 0;
      attemptedFuture = from > 0;
      final request = store.begin(selected.toSet(), fromSeconds: from);
      final response = from > 0
          ? await (bridge as FutureTotpBatchBridge).totpBatchFrom(
              selected,
              windowSeconds: policy.maxWindowSeconds,
              fromSeconds: from,
            )
          : await bridge.totpBatch(
              selected,
              windowSeconds: policy.maxWindowSeconds,
            );
      if (_disposed || generation != _generation) return;
      if (response.status != 200) throw StateError('Codes unavailable');
      if (utf8.encode(response.body).length > 131072) {
        throw const FormatException();
      }
      if (!store.accept(
        request,
        jsonDecode(response.body),
        policy: policy,
        localRetired: response is LocalTotpBatchResponse
            ? response.retired
            : null,
        localSuspended: response is LocalTotpBatchResponse
            ? response.suspended
            : null,
      )) {
        return;
      }
      _futureFallback.removeAll(selected);
      error = null;
      _retryAt = 0;
      for (final id in selected) {
        _eligibleAt[id] = _mono() + _gapAfter(id);
      }
    } catch (e) {
      if (generation == _generation) {
        if (attemptedFuture) _futureFallback.addAll(selected);
        error = 'Generated codes are waiting for your connection.';
        final backoff =
            attemptedFuture || e is FormatException && e.message == 'Expired on arrival'
            ? 3000
            : 15000;
        _retryAt = _mono() + backoff;
        // #502: every bail in this chain was silent; say why codes stall.
        debugPrint('otpanda: code batch request failed (${e.runtimeType}), retry in ${backoff}ms');
      }
    } finally {
      if (generation == _generation) {
        busy = false;
        _notify();
        // Anything still unloaded or expiring on screen goes out at once as
        // the next batch, not on a timer.
        if (!_disposed && _ids.any((id) => _visible(id) && _eligible(id))) {
          scheduleMicrotask(refresh);
        }
      }
    }
  }

  BatchCode? current(String id) => _readable ? store.current(id) : null;
  int? expectedDigits(String id) => store.expectedDigits(id);
  BatchCode? tileCurrent(String id, {bool serverOnly = false}) =>
      _readable ? store.tileCurrent(id, serverOnly: serverOnly) : null;
  bool awaitingBoundary(String id) => _readable && store.awaitingBoundary(id);
  int? get nextBoundaryDelayMs {
    if (!_readable) return null;
    int? next;
    for (final id in _ids) {
      final delay = store.nextBoundaryDelayMs(id);
      if (delay != null && (next == null || delay < next)) next = delay;
    }
    return next;
  }

  Future<bool> copy(String id, {bool serverOnly = false}) async {
    // Copy writes the clipboard: an action, foreground-only like the network
    // scheduling gate, unlike the display reads above.
    if (!_safe) return false;
    final code = tileCurrent(id, serverOnly: serverOnly);
    if (code == null || !code.copyable) return false;
    await Clipboard.setData(ClipboardData(text: code.value));
    return true;
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    store.clear();
    _clock.stop();
    super.dispose();
  }
}
