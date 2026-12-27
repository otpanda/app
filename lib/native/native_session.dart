import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'native_auth.dart';
import 'native_passkey.dart';

enum NativeSessionPhase {
  unknown,
  signedOut,
  signedIn,

  /// Renewal failed twice with fresh challenges. Show sign-in. This is not
  /// proof of revocation and the Keystore key is kept.
  signInRequired,

  /// Outage, rate limit or network: local state kept, retry later.
  offline,
}

/// A single optional presentation-only preparation for a cold renewal.
/// The callback returned by the preparer may only install a staged view.
typedef PrepareColdRenewalView = Future<VoidCallback?> Function(
  NativeSession candidate,
  bool Function() pending,
);

/// Holds the current native session and drives renewal. No UI, no secrets
/// beyond the in-memory access handle.
class NativeSessionController extends ChangeNotifier {
  NativeSessionController(
    this.auth, {
    DateTime Function()? clock,
    void Function() Function(Duration, void Function())? scheduleRetry,
  }) : _now = clock ?? DateTime.now,
       _scheduleRetry = scheduleRetry ?? _timerRetry;

  final NativeAuth auth;
  final DateTime Function() _now;
  PrepareColdRenewalView? prepareColdRenewalView;
  ({int epoch, int boundary, Completer<void> settled})? _coldView;
  int _sessionBoundary = 0;
  bool _disposed = false;
  static final _sessionChanges = <NativeSessionController, int>{};
  static Object? _isolateFinalization;
  static NativeSessionController? _finalizationOwner;
  Object? _exactSignOutFinalization;
  static bool get isolateSignOutPending => _isolateFinalization != null;
  static Object? get disposedSignOutReservation =>
      _finalizationOwner?._disposed == true ? _isolateFinalization : null;

  /// The caller observed the Android process idle after this owner disposed.
  /// Do not retire a different reservation that started during that read.
  static void acceptDisposedNativeSettlement(Object? expected) {
    if (expected != null && identical(expected, disposedSignOutReservation)) {
      _finalizationOwner?.endExactSignOutFinalization(expected);
    }
  }

  bool _deferredEnrollConsume = false, _deferredSeedConsume = false;
  bool? _deferredJournalState;

  bool get exactSignOutFinalizing => _exactSignOutFinalization != null;

  /// A Dart-only replacement cannot publish while its original native settle
  /// is queued. Do not claim this reservation if a transition already started.
  /// Android still compares its exact original registration independently.
  Object? beginExactSignOutFinalization(
    int generation,
    NativeSession expected,
  ) {
    if (_disposed ||
        isolateSignOutPending ||
        _sessionChanges.isNotEmpty ||
        generation != _sessionBoundary ||
        !identical(expected, _session) ||
        !auth.canCaptureSignOutRegistration) {
      return null;
    }
    _finalizationOwner = this;
    return _isolateFinalization = _exactSignOutFinalization = Object();
  }

  void endExactSignOutFinalization(Object token) {
    if (!identical(_exactSignOutFinalization, token)) return;
    _exactSignOutFinalization = null;
    _isolateFinalization = null;
    _finalizationOwner = null;
    final enrollment = _deferredEnrollConsume, seed = _deferredSeedConsume;
    final journal = _deferredJournalState;
    _deferredEnrollConsume = _deferredSeedConsume = false;
    _deferredJournalState = null;
    if (_disposed || _session == null) return;
    if (enrollment) consumeEnrollGrant();
    if (seed) consumeSeedGrant();
    if (journal != null) reportProtectedJournalUnreadable(journal);
  }

  Future<void> _whileChangingSession(Future<void> Function() operation) async {
    if (_disposed || isolateSignOutPending) return;
    _sessionChanges.update(this, (count) => count + 1, ifAbsent: () => 1);
    try {
      await operation();
    } finally {
      final count = _sessionChanges[this];
      if (count != null && count > 1) {
        _sessionChanges[this] = count - 1;
      } else {
        _sessionChanges.remove(this);
      }
    }
  }

  /// Returns a cancel handle for the scheduled action. Injectable so tests
  /// drive the offline retry by hand instead of waiting on real timers.
  final void Function() Function(Duration, void Function()) _scheduleRetry;

  static void Function() _timerRetry(Duration delay, void Function() action) {
    final timer = Timer(delay, action);
    return timer.cancel;
  }

  NativeSessionPhase _phase = NativeSessionPhase.unknown;
  NativeSession? _session;
  bool _protectedCleanupPending = false;
  bool _protectedJournalUnreadable = false;
  bool get protectedLogoutBlocking =>
      _protectedCleanupPending || _protectedJournalUnreadable;
  String? lastError;

  void reportProtectedJournalUnreadable(bool unavailable) {
    if (exactSignOutFinalizing) {
      _deferredJournalState = unavailable;
      return;
    }
    if (_protectedJournalUnreadable == unavailable) return;
    _protectedJournalUnreadable = unavailable;
    _sessionBoundary++;
    if (!_protectedCleanupPending) {
      lastError = unavailable ? 'logout_journal_unavailable' : null;
      notifyListeners();
    }
  }

  /// While a renewal failure leaves the session offline, renewal is retried
  /// on this backoff so pages recover within seconds of the connection
  /// returning instead of waiting for the access token to expire.
  static const List<Duration> offlineRetryDelays = [
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 45),
    Duration(minutes: 2),
  ];
  void Function()? _cancelRetry;
  int _offlineRetryAttempt = 0;

  /// Bumped each time a sign-in attempt fails, so a dismissed error notice
  /// reappears on the next failure even when the message is identical and no
  /// frame rendered with the old one cleared (a fast, synchronous failure).
  int errorVersion = 0;
  int _identityEpoch = 0;
  String? _identityDevice;

  /// Stable across token renewal. Retires every signed-out/device boundary.
  int get identityEpoch => _identityEpoch;

  /// A fresh Dart session for the same native device is a distinct decision.
  int get signOutSessionGeneration => _sessionBoundary;

  NativeSessionPhase get phase => _phase;
  NativeSession? get session => _session;

  void _set(NativeSessionPhase p, [NativeSession? s, String? err]) {
    if (_disposed) return;
    final retired =
        p == NativeSessionPhase.signedOut ||
        p == NativeSessionPhase.signInRequired;
    final next = retired ? null : s?.deviceId ?? _identityDevice;
    if (next != _identityDevice) {
      _identityEpoch++;
      _identityDevice = next;
    }
    if (_phase != p || !identical(_session, s)) _sessionBoundary++;
    _phase = p;
    _session = s;
    lastError = err;
    if (p == NativeSessionPhase.offline) {
      _scheduleOfflineRetry();
    } else {
      _cancelOfflineRetry();
    }
    notifyListeners();
  }

  void _scheduleOfflineRetry() {
    _cancelRetry?.call();
    final delay =
        offlineRetryDelays[min(
          _offlineRetryAttempt,
          offlineRetryDelays.length - 1,
        )];
    _offlineRetryAttempt++;
    _cancelRetry = _scheduleRetry(delay, () {
      _cancelRetry = null;
      if (_phase == NativeSessionPhase.offline) unawaited(_renew());
    });
  }

  void _cancelOfflineRetry() {
    _cancelRetry?.call();
    _cancelRetry = null;
    _offlineRetryAttempt = 0;
  }

  @override
  void dispose() {
    _disposed = true;
    _sessionChanges.remove(this);
    _cancelOfflineRetry();
    super.dispose();
  }

  /// App start: renew from the Keystore key if a device id is stored.
  Future<void> start() => _renew();

  /// Renews now (single-flight inside NativeAuth), e.g. after an API 401.
  Future<void> forceRenew() => _renew();

  Future<void> _renew() => _whileChangingSession(_renewCurrentSession);

  Future<void> _renewCurrentSession() async {
    if (_protectedCleanupPending || _protectedJournalUnreadable) return;
    final epoch = _identityEpoch;
    final preparing = _coldView;
    if (preparing?.epoch == epoch &&
        preparing?.boundary == _sessionBoundary &&
        _phase == NativeSessionPhase.offline) {
      await preparing!.settled.future;
      return;
    }
    try {
      var s = await auth.renew();
      if (_disposed || epoch != _identityEpoch) return;
      // Read the held grant after the await: enrollment may have consumed it
      // while renewal was in flight. Keep its original age and device scope.
      final held = _session;
      if (s != null && held != null) {
        s = s.keepFreshSeedGrantFrom(held);
      }
      if (s == null) {
        _set(NativeSessionPhase.signedOut);
        return;
      }
      final prepare = prepareColdRenewalView;
      if (prepare != null &&
          _phase == NativeSessionPhase.offline &&
          held == null) {
        final candidate = s;
        final boundary = _sessionBoundary;
        bool sameColdSession() =>
            !_disposed &&
            _identityEpoch == epoch &&
            _sessionBoundary == boundary &&
            _phase == NativeSessionPhase.offline &&
            _session == null &&
            !protectedLogoutBlocking;
        final active = _coldView;
        if (active?.epoch == epoch && active?.boundary == boundary) {
          await active!.settled.future;
          return;
        }
        final settled = Completer<void>();
        _coldView = (epoch: epoch, boundary: boundary, settled: settled);
        try {
          final commit = await _prepareColdView(
            candidate,
            prepare,
            sameColdSession,
          );
          if (!sameColdSession()) return;
          if (identical(prepareColdRenewalView, prepare)) {
            try {
              commit?.call();
            } catch (_) {
              // Presentation failure must not change the result of renewal.
            }
          }
          _set(NativeSessionPhase.signedIn, candidate);
        } finally {
          if (identical(_coldView?.settled, settled)) _coldView = null;
          settled.complete();
        }
        return;
      }
      if (!_disposed) _set(NativeSessionPhase.signedIn, s);
    } on NativeAuthException catch (e) {
      if (_disposed || epoch != _identityEpoch || e.kind == 'superseded') {
        return;
      }
      if (e.kind == 'invalid_grant') {
        _set(NativeSessionPhase.signInRequired, null, e.kind);
      } else {
        _set(NativeSessionPhase.offline, _session, e.kind);
      }
    }
  }

  Future<VoidCallback?> _prepareColdView(
    NativeSession candidate,
    PrepareColdRenewalView prepare,
    bool Function() sameColdSession,
  ) async {
    var preparing = true;
    bool pending() =>
        preparing &&
        sameColdSession() &&
        identical(prepare, prepareColdRenewalView);
    try {
      return await prepare(
        candidate,
        pending,
      ).timeout(const Duration(milliseconds: 400));
    } catch (_) {
      // A local presentation cannot block or change the authentication result.
      return null;
    } finally {
      preparing = false;
    }
  }

  /// Returns a bearer valid for at least 60 s, renewing if needed. Null when
  /// there is none (caller shows sign-in or offline state).
  Future<String?> accessToken() async {
    if (isolateSignOutPending) return null;
    final s = _session;
    final fresh =
        s != null && s.accessExpiresAt - _now().millisecondsSinceEpoch > 60000;
    if (!fresh) await _renew();
    return !isolateSignOutPending && _phase == NativeSessionPhase.signedIn
        ? _session?.access
        : null;
  }

  Future<void> signInWithBrowser({String? provider, bool? remember}) => _signIn(
    () => auth.signInWithBrowser(provider: provider, remember: remember),
  );

  Future<void> signupEmail(String email) =>
      _step(() => auth.signupEmail(email));
  Future<void> signupBegin(String email, String code) =>
      _step(() => auth.signupBegin(email, code));
  Future<void> signupAbort() => _step(auth.signupAbort);
  Future<void> signupFinish(PasskeyCreationSource source) =>
      _signIn(() => auth.signupFinish(source));

  Future<void> googleVerifyPasskey(PasskeyAssertionSource source) =>
      _step(() => auth.googleVerifyPasskey(source));
  Future<void> googleVerifyAbort() => _step(auth.googleVerifyAbort);
  Future<void> googleVerifyCheck() =>
      _whileChangingSession(_checkGoogleVerification);

  Future<void> _checkGoogleVerification() async {
    try {
      final s = await auth.googleVerifyCheck();
      if (s != null) {
        _set(NativeSessionPhase.signedIn, s);
      } else {
        notifyListeners();
      }
    } on NativeAuthException catch (e) {
      lastError = e.kind;
      notifyListeners();
    }
  }

  Future<void> googleLinkAbort() => _step(auth.googleLinkAbort);
  Future<void> googleLinkFinish(PasskeyAssertionSource source) =>
      _signIn(() => auth.googleLinkFinish(source));

  Future<void> _step(Future<void> Function() f) async {
    if (exactSignOutFinalizing) return;
    try {
      lastError = null;
      await f();
    } on NativeAuthException catch (e) {
      lastError = e.kind;
    }
    notifyListeners();
  }

  /// The first passkey or device key used the one-time grant: stop offering it.
  void consumeEnrollGrant() {
    if (exactSignOutFinalizing) {
      _deferredEnrollConsume = true;
      return;
    }
    final s = _session;
    if (s == null || s.enrollGrant == null) return;
    _session = NativeSession(
      s.deviceId,
      s.access,
      s.accessExpiresAt,
    ).keepFreshSeedGrantFrom(s);
    notifyListeners();
  }

  /// The offline-key grant was spent or is stale: stop holding it.
  void consumeSeedGrant() {
    if (exactSignOutFinalizing) {
      _deferredSeedConsume = true;
      return;
    }
    final s = _session;
    if (s == null || s.seedGrant == null) return;
    _session = NativeSession(
      s.deviceId,
      s.access,
      s.accessExpiresAt,
      enrollGrant: s.enrollGrant,
      grantAtMs: s.grantAtMs,
    );
  }

  /// The requester has already committed the validated session to OS custody.
  /// Never replace an existing signed-in session through this entry point.
  void adoptPhoneSession(NativeSession session) {
    if (isolateSignOutPending ||
        (_phase != NativeSessionPhase.signedOut &&
            _phase != NativeSessionPhase.signInRequired)) {
      throw const NativeAuthException('already_signed_in');
    }
    _set(NativeSessionPhase.signedIn, session);
  }

  Future<void> signInWithPasskey() => _signIn(auth.signInWithPasskey);

  /// Falls back to the browser when the account needs it (409).
  Future<void> signInWithGoogle({bool? remember}) => _signIn(() async {
    try {
      return await auth.signInWithGoogle(remember: true);
    } on NativeAuthException catch (e) {
      if (e.kind == 'browser_required') {
        return auth.signInWithBrowser(provider: 'google', remember: true);
      }
      rethrow;
    }
  });

  Future<void> _signIn(
    Future<NativeSession> Function() f,
  ) => _whileChangingSession(() async {
    if (protectedLogoutBlocking) return;
    // A new attempt retires the previous failure before it starts, so an
    // error the user dismissed shows again when this attempt fails the same
    // way. errorVersion, not the brief clear, is what re-shows it: a fast
    // failure can re-set the same message before any frame renders the clear.
    if (lastError != null) {
      lastError = null;
      notifyListeners();
    }
    try {
      _set(NativeSessionPhase.signedIn, await f());
    } on NativeAuthException catch (e) {
      // Cancel or failure leaves the previous state, not a false sign-out.
      lastError = e.kind;
      errorVersion++;
      notifyListeners();
    }
  });

  /// A caller observed an exact protected result for this registration. The
  /// old session is no longer display/renewal authority; no OS key is erased
  /// here. Never let a late result sign out a different in-memory device.
  bool acceptProtectedLogout(
    String device, {
    required bool cleanupPending,
    required int expectedSessionGeneration,
    Object? finalization,
  }) {
    if (_disposed ||
        expectedSessionGeneration != _sessionBoundary ||
        !identical(_exactSignOutFinalization, finalization) ||
        !identical(_isolateFinalization, finalization)) {
      return false;
    }
    if (_identityDevice != null && _identityDevice != device) return false;
    auth.fenceProtectedLogoutRenewal();
    _protectedCleanupPending = cleanupPending;
    _protectedJournalUnreadable = false;
    _set(
      NativeSessionPhase.signedOut,
      null,
      cleanupPending ? 'logout_cleanup_pending' : null,
    );
    return true;
  }

  /// Server-confirmed only: local material goes only after logout 204.
  Future<void> signOut() => _whileChangingSession(_legacySignOut);

  Future<void> _legacySignOut() async {
    try {
      await auth.logout();
      _set(NativeSessionPhase.signedOut);
    } on NativeAuthException catch (e) {
      lastError = e.kind;
      notifyListeners();
    }
  }
}
