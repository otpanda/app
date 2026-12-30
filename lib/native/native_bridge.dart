import '../offline_totp/workspace_bootstrap.dart';
import '../offline_totp/workspace_metadata_transport.dart';
import '../transfer/export_routes.dart';
import '../sharing_transport.dart';
import '../transfer/transfer_routes.dart';
import 'native_rule.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import '../browser_session_contract.dart';
import '../recently_deleted.dart';
import '../offline_totp/seed_sync_http.dart'
    show seedSyncPullBase, seedSyncPullRequestAllowed;
import '../offline_totp/seed_sync_channel.dart' show SeedDisableNotice;
import '../offline_totp/seed_enrollment_http.dart'
    show seedSyncRequestAllowed, seedSyncBase;
import '../entry_domains.dart';
import '../google_link.dart';
import '../recovery_contract.dart';
import '../session_contract.dart';
import 'native_assignment.dart';
import 'native_device_routes.dart';
import 'native_email_recovery.dart';
import 'native_google_link.dart';
import 'native_manage_settings.dart';
import '../profile_cache.dart';
import 'native_passkey.dart';
import 'native_profile_cache.dart';
import 'native_realtime.dart';
import 'native_session.dart';

/// Trims and caps a device label at 40 code points (never splits a surrogate
/// pair). Null when empty.
String? cappedDeviceLabel(String? raw) {
  final v = raw?.trim();
  if (v == null || v.isEmpty) return null;
  final runes = v.runes;
  return runes.length > 40 ? String.fromCharCodes(runes.take(40)) : v;
}

/// One bearer-authenticated API request (no cookies, no Origin). The real
/// implementation lives in android_adapters.dart (dart:io).
typedef BearerRequest = Future<SessionResponse> Function(
  String method,
  String path, {
  String? body,
  Map<String, String>? query,
  required String bearer,
});

/// Same as [BearerRequest] plus extra request headers (only the one-time
/// X-OTPanda-Enrollment header is ever sent through it).
typedef HeaderRequest = Future<SessionResponse> Function(
  String method,
  String path, {
  String? body,
  required String bearer,
  required Map<String, String> headers,
});

/// The shared account UI talks to this exactly as it talks to the web bridge.
/// Same allow-listed paths and bodies as tool/session-bootstrap.js; the only
/// difference is where the bearer comes from (NativeSessionController).
/// Runtime passkey, key and session adapters determine whether a protected
/// action can run. Planned native features are not build-time opt-ins.
typedef LocalWorkspaceLease = ({
  bool Function() current,
  Future<bool> Function() verify,
});

class NativeSessionBridge
    implements
        EntryBinBridge,
        UnsyncedWorkBridge,
        BrowserSessionBridge,
        SuccessorSnapshotReadBridge,
        SingleDispatchTagBridge,
        ClientApprovalBridge,
        ProtectionWatchBridge,
        ProtectionPasskeyCapability,
        ConfirmedLogoutBridge,
        ScopedNativeSignOutBridge,
        SessionContinuityBridge,
        WorkspaceVersionsBridge,
        TotpManagementBridge,
        FutureTotpBatchBridge,
        TotpCreationCapability,
        AssignmentBridge,
        RuleBridge,
        EntryManagementBridge,
        EntryDeleteBridge,
        EntryRemovalBridge,
        EntryDomainsBridge,
        AuthEntryBridge,
        FirstPasskeyBridge,
        AdditionalPasskeyBridge,
        RecoveryBridge,
        PasskeyLabelBridge,
        GoogleConnectBridge,
        GoogleLinkBridge,
        RealtimeBridge,
        ProfileCacheBridge,
        ProfileCacheAsyncRead {
  /// Set once after construction (the driver needs this bridge's transport).
  /// Closed OS family sent in the display-only session description.
  final String deviceOs;

  /// Persistent per-install identity cache for the offline settings header.
  final NativeProfileCache profileCache;

  NativeAssignmentDriver? assignment;
  NativeRuleDriver? rules;

  NativeSessionBridge(
    this.controller,
    this._request, {
    this.onLogout,
    this.passkeys,
    this.deviceLabel,
    bool googleAvailable = false,
    bool Function()? googleAvailability,
    this.creation,
    this.headerRequest,
    this.settingsEnabled = false,
    this.deviceOs = 'android',
    NativeProfileCache? profileCache,
    RealtimeConnector? realtimeConnector,
    RealtimeConnector? verifyWaitConnector,
    int Function()? now,
  }) : profileCache = profileCache ?? NativeProfileCache(),
       _verifyConnect = verifyWaitConnector,
       _googleAvailability = googleAvailability ?? (() => googleAvailable),
       _now = now ?? (() => DateTime.now().millisecondsSinceEpoch) {
    if (realtimeConnector != null) {
      _realtime = NativeRealtimeClient(
        mint: _mintTicket,
        connect: realtimeConnector,
        onRevoked: () async {
          await controller.forceRenew();
        },
      );
      _lastPhase = controller.phase;
      controller.addListener(_onPhase);
    }
  }

  @override
  String profileRead(String ownerId, String sessionId) =>
      profileCache.profileRead(ownerId, sessionId);

  @override
  void profileWrite(
    String ownerId,
    String sessionId,
    String email,
    String? googlePicture, {
    String? name,
  }) => profileCache.profileWrite(
    ownerId,
    sessionId,
    email,
    googlePicture,
    name: name,
  );

  @override
  void profileClear() => profileCache.profileClear();

  /// No other tabs on native: the cache is never revoked from outside.
  @override
  bool get profileRevoked => false;

  @override
  void onProfileRevoked(void Function() listener) {}

  @override
  Future<String> profileReadDeferred(String ownerId, String sessionId) =>
      profileCache.profileReadDeferred(ownerId, sessionId);

  NativeSessionPhase? _lastPhase;
  String? _rejectedAccess;

  /// Session changes drive realtime: signed out tears the socket down (the
  /// listeners stay), and a session coming back reconnects an ended run.
  void _onPhase() {
    final p = controller.phase, before = _lastPhase;
    _lastPhase = p;
    if (p == NativeSessionPhase.signedOut ||
        p == NativeSessionPhase.signInRequired) {
      if (p != before) _realtime?.sessionEnded();
    } else if (p == NativeSessionPhase.signedIn) {
      // Only a session the server has not already rejected can restart an
      // ended run: a fresh sign-in, or a renewal that issued a new token.
      final a = controller.session?.access;
      if (a != null && a != _rejectedAccess) _realtime?.sessionRestored();
    }
  }

  /// App foreground state for realtime (resumed = true). Safe to call
  /// repeatedly; without a connector it does nothing.
  void realtimeSetForeground(bool foreground) =>
      _realtime?.setForeground(foreground);

  /// Stops listening to the session. Call when the bridge is discarded.
  void disposeRealtime() {
    if (_realtime == null) return;
    controller.removeListener(_onPhase);
    _realtime!.sessionEnded();
  }

  /// A ticket request, or a TicketPause when no request could be made. The
  /// bridge's own pause answer is never mistaken for a server 503: a signed
  /// out or rejected session ends realtime, a restoring or offline one waits.
  Future<SessionResponse> _mintTicket() async {
    // The server already rejected this exact token twice: no request, wait for
    // a renewal or sign-in that yields a different one.
    if (_rejectedAccess != null &&
        controller.session?.access == _rejectedAccess) {
      throw const TicketPause(ended: true);
    }
    final r = await _call('POST', '/auth/realtime/ticket');
    final p = controller.phase;
    final over =
        p == NativeSessionPhase.signedOut ||
        p == NativeSessionPhase.signInRequired;
    if (r.status == 401 && over) throw const TicketPause(ended: true);
    if (!identical(r, _paused)) return r;
    if (p == NativeSessionPhase.signedIn) {
      _rejectedAccess = controller.session?.access;
    }
    throw TicketPause(ended: over || p == NativeSessionPhase.signedIn);
  }

  static const _paused = SessionResponse(503, '{}');

  NativeRealtimeClient? _realtime;

  /// Foreground-only realtime hints. No connector (tests, other builds) means
  /// no realtime, and the listener is never called.
  @override
  /// Subscribes to realtime hints. A hint is passed straight through: the Codes
  /// controller answers it with its own refresh, and that read is handed to the
  /// offline snapshot, so one hint costs one read (app#725).
  void Function() realtimeSubscribe(void Function(String reason) listener) =>
      _realtime?.subscribe(listener) ?? () {};

  final PasskeyAssertionSource? passkeys;
  final int Function() _now;

  /// Best-effort display label (user-set device name, else model), or null.
  final Future<String?> Function()? deviceLabel;
  String? _describedKey;
  String? _blockedKey;
  int _retryAt = 0;
  bool _describing = false;
  static const _describeBackoffMs = 60000;

  @override
  bool get canAddTotp => true;

  final NativeSessionController controller;
  final BearerRequest _request;
  final HeaderRequest? headerRequest;

  /// OS passkey creation (Credential Manager). Null: not offered.
  final PasskeyCreationSource? creation;
  final void Function()? onLogout;

  static const _reads = {
    '/v1/manage/account',
    '/v1/manage/session',
    // Opt-in identity view the profile cache keys on (#515); without it the
    // allowlist throw silently starves the cache write (#518).
    '/v1/manage/session?view=cache-v1',
    '/v1/manage/entries',
    '/v1/manage/active-codes',
    '/v1/manage/sources',
    '/v1/manage/unassigned',
    '/v1/manage/unassigned-context',
  };

  @override
  Future<void> get ready async {}

  @override
  String get status =>
      controller.phase == NativeSessionPhase.signedIn ||
          controller.phase == NativeSessionPhase.offline ||
          controller.phase == NativeSessionPhase.unknown
      ? _sessionStatus
      : (controller.auth.signupStage ??
            controller.auth.googleLinkStage ??
            controller.auth.googleVerifyStage ??
            _sessionStatus);

  String get _sessionStatus => switch (controller.phase) {
    NativeSessionPhase.signedIn => 'restored',
    NativeSessionPhase.offline => 'session-paused',
    NativeSessionPhase.unknown => 'restoring',
    _ => 'sign-in-required',
  };

  @override
  int get accessExpiresAt => controller.session?.accessExpiresAt ?? 0;

  @override
  Future<void> maintain() async {
    final token = await controller.accessToken();
    if (token == null) {
      if (controller.phase != NativeSessionPhase.offline) _resetDescribe();
      return;
    }
    _kickDescribe();
  }

  void _resetDescribe() {
    _describedKey = null;
    _blockedKey = null;
    _retryAt = 0;
  }

  /// Never awaited by maintain(): a stalled label source or request cannot hold
  /// up token upkeep. One attempt at a time, bounded by a deadline.
  void _kickDescribe() {
    if (deviceLabel == null || _describing || _now() < _retryAt) return;
    _describing = true;
    unawaited(
      _describe()
          .timeout(const Duration(seconds: 10))
          .catchError((Object _) {
            _retryAt = _now() + _describeBackoffMs;
          })
          .whenComplete(() => _describing = false),
    );
  }

  /// Tells the server what to call this session (display only). Keyed by the
  /// session (device id) plus label: sent once per session, again when either
  /// changes. 400/403/405 mean the server will not take it (flag off, wrong
  /// route): stop for this key. Other failures back off. Never affects the session.
  Future<void> _describe() async {
    final get = deviceLabel!;
    final id = controller.session?.deviceId;
    if (id == null) return;
    final name = cappedDeviceLabel(await get());
    final key = '$id|${name ?? ''}';
    if (_describedKey == key || _blockedKey == key) return;
    final r = await _call(
      'POST',
      '/v1/manage/session/describe',
      body: jsonEncode({'browser': null, 'os': deviceOs, 'name': name}),
    );
    if (r.status == 200) {
      _describedKey = key;
    } else if (r.status == 400 || r.status == 403 || r.status == 405) {
      _blockedKey = key;
    } else {
      _retryAt = _now() + _describeBackoffMs;
    }
  }

  /// True on the Google flavor with Play Services (OS Google sign-in).
  final bool Function() _googleAvailability;
  bool get googleAvailable => _googleAvailability();

  // Shared sign-in screen (AuthEntry). Same screen as web; only the platform
  // action differs. Failures land in controller.lastError.
  @override
  String get email => controller.auth.googleLinkEmail;
  @override
  String get pendingLabel => controller.auth.googleVerifyNumber;

  // ---- Recovery, security settings, passkey rename, Google link. Contract:
  // native-settings-parity-CONTRACT-ef156abe. Hosts provide the actual
  // runtime adapter through [settingsEnabled]. Approval
  // of new-device sign-ins is never offered: it answers 503
  // local_verification_unavailable. Deny works.
  final bool settingsEnabled;

  late final NativeManageSettings? _manage = settingsEnabled && passkeys != null
      ? NativeManageSettings(
          passkeys: passkeys!,
          nowMs: _now,
          request: (m, p, b) async {
            final r = await _call(m, p, body: b == null ? null : jsonEncode(b));
            Map<String, dynamic>? body;
            try {
              final j = jsonDecode(r.body);
              if (j is Map<String, dynamic>) body = j;
            } catch (_) {}
            return (status: r.status, body: body);
          },
        )
      : null;

  late final NativeEmailRecovery? _email = settingsEnabled && creation != null
      ? NativeEmailRecovery(
          post: controller.auth.post,
          creation: creation!,
          nowMs: _now,
        )
      : null;

  NativeManageSettings get _m =>
      _manage ?? (throw UnsupportedError('Not available on this device.'));
  NativeEmailRecovery get _e =>
      _email ?? (throw UnsupportedError('Not available on this device.'));

  @override
  bool get recoveryAvailable => _manage != null;

  late final NativeGoogleConnect? _connect = _manage == null
      ? null
      : NativeGoogleConnect(
          settings: _manage,
          browser: controller.auth.browser,
          apiOrigin: controller.auth.apiOrigin,
          nowMs: _now,
        );

  @override
  bool get googleConnectAvailable => _connect != null;
  @override
  Future<String> connectGoogle() async => _connect?.connect() ?? 'unavailable';
  @override
  String takeGoogleLinkResult() => _connect?.takeResult() ?? '';

  /// Disconnect uses the same recovery step-up as web: kind google-unlink, no
  /// target, one fresh passkey assertion bound to that change. Only with the
  /// settings switch (same as every other settings action). A success can
  /// invalidate Google-authenticated sessions, including this one: the next
  /// call then gets a 401, the renew is refused (invalid_grant) and the
  /// controller goes to signInRequired with the key kept.
  @override
  bool get googleDisconnectAvailable => recoveryAvailable;
  @override
  Future<void> disconnectGoogle() async =>
      _m.recoveryChange(const RecoveryChange(RecoveryKind.googleUnlink));

  /// Local-verification approval is not available on any client.
  @override
  bool get enrolledClientApprovalAvailable => false;

  @override
  Future<RecoveryStatus> recoveryStatus() async =>
      RecoveryStatus.fromJson(await _m.recoveryStatus());

  @override
  Future<void> recoveryChange(RecoveryChange change) async =>
      _m.recoveryChange(change);

  @override
  Future<void> recoveryCancelRequest(String requestId) async =>
      _m.cancelRequest(requestId);

  @override
  Future<void> renamePasskey(String credentialId, String? label) async =>
      _m.renamePasskey(credentialId, label);

  @override
  Future<void> emailRecoveryStart(String email) async => _e.start(email);
  @override
  Future<DateTime> emailRecoveryVerify(String email, String code) async =>
      _e.verify(email, code);
  @override
  Future<void> emailRecoverySendCompletionCode(String email) async =>
      _e.sendCompletionCode(email);
  @override
  Future<void> emailRecoveryComplete(String email, String code) async =>
      _e.complete(email, code);

  /// Google: the OS account sheet when the SDK is there, otherwise the
  /// browser handoff (also what controller does on browser_required).
  @override
  Future<void> googleStart(bool remember) => googleAvailable
      ? controller.signInWithGoogle(remember: true)
      : controller.signInWithBrowser(provider: 'google', remember: true);

  /// INTERIM for account creation: no native register route exists, so it
  /// uses the browser handoff.
  /// Native signup: no proof sends the code; with a code it verifies it and
  /// prepares the passkey ceremony (status then becomes 'signup-ready').
  @override
  Future<void> signupEmail(String email, [String proof = '']) async {
    final a = email.trim();
    if (proof.isEmpty) return controller.signupEmail(a);
    return controller.signupBegin(a, proof.replaceAll(RegExp(r'[\s-]'), ''));
  }

  /// Only kind "link" exists natively: an OS passkey step-up by the owner of
  /// the existing account. No email step.
  @override
  Future<void> googleContinue(String action, [String proof = '']) async {
    if (action == 'link-cancel') return controller.googleLinkAbort();
    final p = passkeys;
    if (action != 'link' ||
        p == null ||
        controller.auth.googleLinkStage == null) {
      throw StateError('Start Google sign-in again.');
    }
    await controller.googleLinkFinish(p);
  }

  @override
  bool get protectionPasskeyAvailable =>
      (passkeys?.available ?? false) &&
      controller.auth.googleVerifyPasskeyAvailable;

  Future<String>? _verifyFlight;

  /// Single flight: a hint, the retry timer and the person's tap can arrive
  /// together; they share one status read and one completion, so exactly one
  /// request can create the device and one sign-in is committed.
  @override
  Future<String> protectionContinue(String action) {
    if (action == 'passkey') {
      return _verifyFlight ??= _verifyPasskey().whenComplete(() {
        _verifyFlight = null;
      });
    }
    if (action != 'check') {
      return Future.error(UnsupportedError('Not available on this device.'));
    }
    return _verifyFlight ??= _verifyOnce().whenComplete(() {
      _verifyFlight = null;
    });
  }

  Future<String> _verifyPasskey() async {
    if (controller.phase == NativeSessionPhase.signedIn) return 'approved';
    final p = passkeys;
    if (p == null || !protectionPasskeyAvailable) return 'waiting';
    // Use the normal single-flight completion. Read status after an unknown
    // finish outcome rather than replaying the one-use OS assertion.
    await controller.googleVerifyPasskey(p);
    if (controller.lastError == 'cancelled' ||
        controller.auth.googleVerifyStage == null) {
      return 'waiting';
    }
    return _verifyOnce();
  }

  Future<String> _verifyOnce() async {
    if (controller.phase == NativeSessionPhase.signedIn) return 'approved';
    if (controller.auth.googleVerifyStage == null) {
      throw StateError('Start Google sign-in again.');
    }
    try {
      await controller.googleVerifyCheck();
    } finally {
      _armVerifyRetry();
    }
    if (controller.phase == NativeSessionPhase.signedIn) return 'approved';
    if (controller.auth.googleVerifyStage == null) {
      throw StateError('Verification did not complete. Start again.');
    }
    return 'waiting';
  }

  final RealtimeConnector? _verifyConnect;
  void Function(String)? _verifyListener;
  Timer? _verifyRetry;
  int _verifyRetryMs = 2000;

  /// Completion after an approval can fail transiently (the repeat is safe:
  /// the server answers an identical repeat with the same outcome). The socket
  /// sends nothing after the decision, so retry on a doubling backoff, 2 s up to
  /// 30 s, only while an approved attempt is still held. This is a retry of one
  /// request, not polling.
  void _armVerifyRetry() {
    _verifyRetry?.cancel();
    _verifyRetry = null;
    if (!controller.auth.googleVerifyApproved) {
      _verifyRetryMs = 2000;
      return;
    }
    final ms = _verifyRetryMs;
    _verifyRetryMs = min(30000, _verifyRetryMs * 2);
    _verifyRetry = Timer(Duration(milliseconds: ms), () {
      if (controller.auth.googleVerifyStage != null) {
        _verifyListener?.call('changed');
      }
    });
  }

  /// Content-free hints while a Google verification is held, from the same
  /// kind of per-attempt socket the web requester uses (one-use ticket minted
  /// with this install's key, closes by the attempt deadline, the server only
  /// ever sends {"v":1,"t":"changed"}). The shared screen re-reads status on
  /// every 'changed'. There is no periodic poll. While not connected the only
  /// reads are the reconnect attempts, on a 1 s doubling backoff capped at 30 s
  /// with jitter; a socket that closes within 10 s of opening counts as a
  /// failure. Without a connector, or while the route is absent, that backoff
  /// loop is the whole mechanism.
  @override
  void Function() protectionWatch(void Function(String reason) listener) {
    final connect = _verifyConnect;
    var stopped = false, failures = 0;
    Timer? timer;
    RealtimeSocket? socket;
    StreamSubscription<String>? sub;
    DateTime? openedAt;
    final rnd = Random();
    bool held() => controller.auth.googleVerifyStage != null;
    late void Function() stop;
    late Future<void> Function() open;
    void tell(String reason) {
      if (stopped) return;
      if (!held()) {
        listener('closed');
        stop();
        return;
      }
      listener(reason);
    }

    stop = () {
      stopped = true;
      timer?.cancel();
      _verifyRetry?.cancel();
      _verifyRetry = null;
      if (identical(_verifyListener, tell)) _verifyListener = null;
      unawaited(sub?.cancel());
      socket?.close();
    };

    void retry() {
      if (stopped) return;
      timer?.cancel();
      final base = min(30000, 1000 * (1 << min(max(failures - 1, 0), 5)));
      timer = Timer(
        Duration(milliseconds: (base * (0.8 + 0.4 * rnd.nextDouble())).round()),
        () => unawaited(open()),
      );
    }

    open = () async {
      if (stopped) return;
      if (!held()) {
        tell('closed');
        return;
      }
      try {
        final ticket = connect == null
            ? null
            : await controller.auth.googleVerifyWaitTicket();
        if (stopped || !held()) {
          if (!stopped) tell('closed');
          return;
        }
        if (ticket == null) throw const FormatException();
        final ws = await connect!(['otpanda.v1', ticket]);
        if (stopped || !held()) {
          ws.close();
          return;
        }
        if (ws.protocol != 'otpanda.v1') {
          ws.close();
          throw const FormatException();
        }
        socket = ws;
        openedAt = DateTime.now();
        sub = ws.messages.listen(
          (v) {
            if (v == '{"v":1,"t":"changed"}') tell('changed');
          },
          onDone: () {
            socket = null;
            final stable =
                openedAt != null &&
                DateTime.now().difference(openedAt!).inMilliseconds >= 10000;
            failures = stable ? 0 : failures + 1;
            openedAt = null;
            tell('changed');
            retry();
          },
          onError: (_) {},
        );
        tell('changed');
      } catch (_) {
        failures++;
        tell('changed'); // one status read per failed attempt, then back off
        retry();
      }
    };

    _verifyListener = tell;
    _verifyRetryMs = 2000;
    unawaited(open());
    return stop;
  }

  @override
  Future<String> clientApproval(
    String action, [
    String pendingId = '',
    String number = '',
  ]) async {
    final m = _m;
    switch (action) {
      case 'status':
        final s = await m.securityStatus();
        return jsonEncode({'pending': s['pending'] ?? const []});
      case 'approve':
        return m.approveWithNumber(pendingId, number);
      case 'deny':
        await m.denyPending(pendingId);
        return 'denied';
      default:
        throw UnsupportedError('Not available on this device.');
    }
  }

  /// Same actions as the web bridge. approve and approve-change are never
  /// available (503 on every client); deny is.
  @override
  Future<String> security(
    String action, [
    bool enabled = false,
    String pendingId = '',
  ]) async {
    final m = _m;
    switch (action) {
      case 'status':
        return jsonEncode(await m.securityStatus());
      case 'toggle':
        await m.setExtraVerification(enabled);
        return '{}';
      case 'request-change':
        return jsonEncode(await m.requestSecurityChange(enabled));
      case 'consume-change':
        return jsonEncode(await m.consumeSecurityChange(pendingId));
      case 'deny':
        await m.denyPending(pendingId);
        return '{}';
      default:
        throw UnsupportedError('Not available on this device.');
    }
  }

  @override
  Future<void> start(String mode) async {
    if (mode == 'google') return googleStart(true);
    if (mode == 'login') {
      // OS passkey when Credential Manager is available (google flavor);
      // otherwise the browser handoff (fdroid has no native passkey).
      return (passkeys?.available ?? false)
          ? controller.signInWithPasskey()
          : controller.signInWithBrowser();
    }
  }

  /// 'signup-ready': create the passkey through the OS and finish signup.
  @override
  Future<void> passkey() async {
    final c = creation;
    if (controller.auth.signupStage != 'signup-ready' || c == null) {
      throw StateError('Start sign-up again.');
    }
    await controller.signupFinish(c);
  }

  /// "Other ways to continue": drops any signup in progress and its pending key.
  @override
  void clear() {
    unawaited(controller.signupAbort());
    unawaited(controller.googleLinkAbort());
    unawaited(controller.googleVerifyAbort());
  }

  @override
  void logout() {
    assignment?.clear();
    rules?.clear();
    _resetDescribe();
    onLogout?.call();
  }

  Future<ScopedSignOutResult> Function()? protectedSignOut;

  @override
  bool get canUseProtectedSignOut => protectedSignOut != null;

  @override
  Future<ScopedSignOutResult> signOutWithProtectedReceipt() async {
    final run = protectedSignOut;
    if (run == null) return ScopedSignOutResult.unconfirmed;
    final outcome = await run();
    if (outcome == ScopedSignOutResult.complete ||
        outcome == ScopedSignOutResult.confirmedCleanupPending) {
      clearConfirmedSignOutPresentation();
    }
    return outcome;
  }

  void clearConfirmedSignOutPresentation() {
    assignment?.clear();
    rules?.clear();
    _resetDescribe();
  }

  @override
  bool get retainsLocalOnLogoutFailure => true;
  @override
  Future<bool> logoutAndWait() async {
    assignment?.clear();
    rules?.clear();
    _resetDescribe();
    await controller.signOut();
    return controller.phase == NativeSessionPhase.signedOut;
  }

  /// One attempt, and on 401 one renewal then one retry. A second 401 or a
  /// renewal that cannot finish is reported as 503 (session paused) like the
  /// web bridge, never as proof the account is signed out.
  Future<SessionResponse> localLockPost(String path, String body) {
    if (!{
      '/v1/manage/local-lock/begin',
      '/v1/manage/local-lock/finish',
    }.contains(path)) {
      throw ArgumentError('Unsupported local action');
    }
    return _call('POST', path, body: body);
  }

  Future<SessionResponse> _call(
    String method,
    String path, {
    String? body,
    Map<String, String>? query,
    Map<String, String>? headers,
    bool Function()? canDispatch,
    Future<bool> Function()? verify,
  }) async {
    const retiredRead = SessionResponse(409, '{}');
    // A 429 on a read is the server asking us to slow down, not an answer: wait
    // the time it asks for and ask again, twice at most. A sign-in sends a burst
    // of reads at once, and treating that refusal as final left a device that
    // had signed in perfectly with an empty offline workspace and "codes aren't
    // ready on this device" for good (production logs, Dec 30). Writes are never
    // repeated here.
    var throttleRetries = 0;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (canDispatch?.call() == false) return retiredRead;
      final token = await controller.accessToken();
      if (canDispatch?.call() == false) return retiredRead;
      if (token == null) {
        return controller.phase == NativeSessionPhase.offline
            ? _paused
            : const SessionResponse(401, '{}');
      }
      if (verify != null && !await verify()) return retiredRead;
      if (canDispatch?.call() == false) return retiredRead;
      final h = headers;
      final r = h == null
          ? await _request(
              method,
              path,
              body: body,
              query: query,
              bearer: token,
            )
          : await (headerRequest ??
                (m, p, {body, required bearer, required headers}) async =>
                    throw StateError('Not available on this device.'))(
              method,
              path,
              body: body,
              bearer: token,
              headers: h,
            );
      if (verify != null && !await verify()) return retiredRead;
      if (canDispatch?.call() == false) return retiredRead;
      if (r.status != 401) {
        if (method == 'GET' &&
            r.status == 429 &&
            r.retryAfterSeconds != null &&
            throttleRetries < 2) {
          throttleRetries++;
          await Future<void>.delayed(_throttleDelay(r));
          if (canDispatch?.call() == false) return retiredRead;
          attempt--; // a throttle wait does not spend the 401 renewal budget
          continue;
        }
        return r;
      }
      if (canDispatch?.call() == false) return retiredRead;
      await controller.forceRenew();
    }
    return _paused;
  }

  /// The wait a 429 asks for: the server's own Retry-After (30 s on the native
  /// read budget), never under a second and never over 45 s, so a read cannot
  /// hang its caller indefinitely. A 429 without one is not waited on: the
  /// server did not say it would lift, so the caller gets the refusal as before.
  static Duration _throttleDelay(SessionResponse r) =>
      Duration(seconds: (r.retryAfterSeconds ?? 1).clamp(1, 45));

  /// Owned-entry edits. Exact keys, label trimmed to 1..120, account null
  /// clears it. One request, never repeated by this code: a 401 is renewed and
  /// retried by [_call] only because the server rejected it before any write.
  /// Anything but a typed 200 {ok:true} is "not confirmed".
  Future<void> _entryEdit(
    String kind,
    Map<String, dynamic> body, {
    bool unreachableAsOffline = false,
  }) async {
    final SessionResponse r;
    try {
      r = await _call('POST', '/v1/manage/entry/$kind', body: jsonEncode(body));
    } on StateError {
      rethrow;
    } catch (_) {
      if (!unreachableAsOffline) throw StateError('Not confirmed');
      throw const _EntryEditUnreachable();
    }
    if (r.status >= 500 && unreachableAsOffline) {
      throw const _EntryEditUnreachable();
    }
    var ok = false;
    try {
      final v = r.body.length <= 1024 ? jsonDecode(r.body) : null;
      ok = r.status == 200 && v is Map && v['ok'] == true;
    } on FormatException {
      ok = false;
    }
    if (!ok) throw StateError('Not confirmed');
  }

  /// Keeps a rename offline when the server cannot be reached. Null in
  /// builds without an offline workspace.
  bool Function(String entryId, String field, String value)? offlineTextEdit;

  /// Hides an entry and queues its deletion when the server cannot be reached.
  /// Null in builds without an offline workspace.
  bool Function(String entryId)? offlineDelete;

  /// Re-reads the server's entry list and rebuilds the offline snapshot, which
  /// is what Codes are drawn from. Called after a restore, on a realtime hint and
  /// on resume, so the list matches the server without waiting for the next
  /// admission (app#723). Null in builds without an offline workspace.
  Future<void> Function()? refreshEntryList;

  /// Records a delete the server confirmed: the entry leaves the stored
  /// snapshot at once, then the snapshot is rebuilt. Null in builds without an
  /// offline workspace.
  Future<void> Function(String entryId)? entryDeleted;

  /// Deletions still queued on this device, as rows Recently deleted can show
  /// before they sync. Null in builds without an offline workspace.
  List<DeletedEntry> Function()? queuedDeletes;

  /// Restores an entry whose deletion is still queued here: drops the queued
  /// delete so the entry comes back with no network. False when there is no
  /// queued delete for it. Null in builds without an offline workspace.
  bool Function(String entryId)? restoreQueuedDelete;
  LocalWorkspaceLease Function()? captureLocalWorkspace;

  Future<bool> _verifyLocalWorkspace(LocalWorkspaceLease? lease) async =>
      lease == null ||
      (lease.current() && await lease.verify() && lease.current());

  /// Count of changes still waiting to sync, from the offline queue.
  int Function()? unsyncedWork;

  @override
  int get unsyncedCount {
    try {
      return unsyncedWork?.call() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  static final _entryId = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  @override
  Future<Map<String, List<String>>> readEntryDomains() async {
    final r = await _call('GET', '/v1/manage/entry/domains');
    if (r.status != 200) throw StateError('Not available');
    try {
      return parseEntryDomains(r.body);
    } on FormatException {
      throw StateError('Not available');
    }
  }

  @override
  Future<List<String>> replaceEntryDomains(
    String entryId,
    List<String> domains,
  ) async {
    final body = entryDomainsBody(entryId, domains);
    if (body == null) throw StateError('Website change required');
    final sent = (body['domains'] as List).cast<String>();
    // One request. The 401 renew-and-retry in _call only happens before the
    // server has accepted anything.
    final r = await _call(
      'POST',
      '/v1/manage/entry/domains',
      body: jsonEncode(body),
    );
    if (!entryDomainsConfirmed(r.status, r.body, sent)) {
      throw StateError('Not confirmed');
    }
    return sent;
  }

  @override
  Future<void> deleteEntry(String entryId) async {
    if (!_entryId.hasMatch(entryId)) throw ArgumentError('Invalid entry');
    final local = captureLocalWorkspace?.call();
    try {
      await _entryEdit('delete', {
        'entryId': entryId,
      }, unreachableAsOffline: true);
      // The server took the delete, so the entry is gone from its list: drop it
      // from the stored snapshot first, then rebuild so Codes match it now
      // (app#723).
      try {
        await entryDeleted?.call(entryId);
      } catch (_) {}
    } on _EntryEditUnreachable {
      // Deleting is a soft delete: the entry leaves the list at once and the
      // queued deletion replays on reconnect.
      if (!await _verifyLocalWorkspace(local) ||
          local?.current() == false ||
          !(offlineDelete?.call(entryId) ?? false)) {
        throw StateError('Not confirmed');
      }
    }
  }

  /// Recently deleted: what the server still holds for this owner. The 48-hour
  /// window and the countdown both come from the server's own timestamps.
  @override
  Future<DeletedEntries> fetchDeletedEntries() async {
    final queued = _queuedDeletedEntries();
    final SessionResponse r;
    try {
      r = await _call('POST', '/v1/manage/entry/bin', body: '{}');
    } catch (_) {
      // Being offline is not a failed read: this device still knows what it
      // deleted itself (app#715).
      if (queued.isEmpty) rethrow;
      return DeletedEntries(queued, serverUnavailable: true);
    }
    if (identical(r, _paused) || r.status == 503) {
      return DeletedEntries(queued, serverUnavailable: true);
    }
    // The server caps the bin at 500 rows; 512 KiB leaves room for that without
    // turning a large bin into a failed load.
    if (r.status != 200 || r.body.length > 524288) {
      // A refused or failed read is not proof that the bin is empty either: the
      // rows this device queued are still real, so they are shown and the page
      // says the server list was not reached (app#718 review).
      if (queued.isNotEmpty) {
        return DeletedEntries(queued, serverUnavailable: true);
      }
      throw StateError('Not available');
    }
    Object? decoded;
    try {
      decoded = jsonDecode(r.body);
    } on FormatException {
      throw StateError('Not available');
    }
    final raw = decoded is Map ? decoded['entries'] : null;
    if (raw is! List) throw StateError('Not available');
    final server = [for (final item in raw) ?DeletedEntry.fromJson(item)];
    // A queued deletion the server already lists has synced; the drain clears
    // the record, so the server's row wins and the entry is not listed twice.
    final onServer = {for (final entry in server) entry.id};
    return DeletedEntries([
      for (final entry in queued)
        if (!onServer.contains(entry.id)) entry,
      ...server,
    ]);
  }

  List<DeletedEntry> _queuedDeletedEntries() {
    try {
      return queuedDeletes?.call() ?? const <DeletedEntry>[];
    } catch (_) {
      return const <DeletedEntry>[];
    }
  }

  /// Puts a deleted entry back. A 200 alone is not enough: the body has to say
  /// the entry is live again, so a refusal is never shown as a restore.
  @override
  Future<void> restoreEntry(String entryId) async {
    if (restoreQueuedDelete?.call(entryId) ?? false) {
      // The delete had not reached the server: the entry is back, and there is
      // nothing left to undo. If it was on its way, the drain sees the restore
      // intent and undoes it there (app#715).
      return;
    }
    final reply = await restoreEntryRemote(entryId);
    if (!reply.ok) throw StateError('Not confirmed');
    // The entry is live again on the server: rebuild the snapshot so it is in
    // Codes immediately instead of on the next admission (app#723).
    try {
      await refreshEntryList?.call();
    } catch (_) {}
  }

  /// Puts a deleted entry back on the server. A 200 alone is not enough: the
  /// body has to say the entry is live again, so a refusal is never shown as a
  /// restore. Returns whether the server confirmed it.
  Future<({int status, bool ok})> restoreEntryRemote(String entryId) async {
    final r = await _call(
      'POST',
      '/v1/manage/entry/restore',
      body: jsonEncode({'entryId': entryId}),
    );
    var ok = false;
    if (r.status == 200 && r.body.length <= 1024) {
      try {
        final v = jsonDecode(r.body);
        ok = v is Map && v['ok'] == true;
      } on FormatException {
        ok = false;
      }
    }
    return (status: r.status, ok: ok);
  }

  /// Confirms a queued deletion with the server. The status alone is not
  /// enough: a 200 has to carry `{ok:true}` before the record is cleared.
  Future<({int status, bool ok})> deleteEntryRemote(String entryId) async {
    try {
      final r = await _call(
        'POST',
        '/v1/manage/entry/delete',
        body: jsonEncode({'entryId': entryId}),
      );
      var ok = false;
      if (r.status == 200 && r.body.length <= 1024) {
        try {
          final v = jsonDecode(r.body);
          ok = v is Map && v['ok'] == true;
        } on FormatException {
          ok = false;
        }
      }
      return (status: r.status, ok: ok);
    } catch (_) {
      return (status: 0, ok: false);
    }
  }

  @override
  Future<void> removeSharedEntry(String entryId) async {
    if (!_entryId.hasMatch(entryId)) throw ArgumentError('Invalid entry');
    await _entryEdit('remove', {'entryId': entryId});
  }

  @override
  Future<void> renameEntry(String entryId, String label) async {
    final local = captureLocalWorkspace?.call();
    final v = label.trim();
    if (!_entryId.hasMatch(entryId) || v.isEmpty || v.length > 120) {
      throw StateError('Entry change required');
    }
    try {
      await _entryEdit('rename', {
        'entryId': entryId,
        'label': v,
      }, unreachableAsOffline: true);
    } on _EntryEditUnreachable {
      if (!await _verifyLocalWorkspace(local) ||
          local?.current() == false ||
          !(offlineTextEdit?.call(entryId, 'label', v) ?? false)) {
        throw StateError('Not confirmed');
      }
    }
  }

  @override
  Future<void> updateAccount(String entryId, String? account) async {
    final local = captureLocalWorkspace?.call();
    final v = account?.trim();
    if (!_entryId.hasMatch(entryId) ||
        (account != null && (v!.isEmpty || v.length > 120))) {
      throw StateError('Entry change required');
    }
    try {
      await _entryEdit('account', {
        'entryId': entryId,
        'accountName': v,
      }, unreachableAsOffline: true);
    } on _EntryEditUnreachable {
      if (v == null ||
          !await _verifyLocalWorkspace(local) ||
          local?.current() == false ||
          !(offlineTextEdit?.call(entryId, 'account', v) ?? false)) {
        throw StateError('Not confirmed');
      }
    }
  }

  /// Assignment POSTs: only the three assignment paths with their exact key
  /// sets, no query, bearer from the session. Small JSON object answers only.
  Future<({int status, Map<String, dynamic>? body})> assignmentPost(
    String path,
    Map<String, dynamic> body,
  ) async {
    if (!assignmentRequestAllowed(path, body)) {
      throw StateError('Assignment request required');
    }
    final r = await _call('POST', path, body: jsonEncode(body));
    Map<String, dynamic>? parsed;
    try {
      final v = r.body.length <= 16384 ? jsonDecode(r.body) : null;
      if (v is Map<String, dynamic>) parsed = v;
    } on FormatException {
      parsed = null;
    }
    return (status: r.status, body: parsed);
  }

  Future<({int status, Map<String, dynamic>? body})> rulePost(
    String path,
    Map<String, dynamic> body,
  ) async {
    if (!ruleRequestAllowed(path, body)) {
      throw StateError('Rule request required');
    }
    final r = await _call('POST', path, body: jsonEncode(body));
    final b = r.body.length <= 16384 ? jsonDecode(r.body) : null;
    return (status: r.status, body: b is Map<String, dynamic> ? b : null);
  }

  @override
  Future<String> rulesCapabilities() async {
    final session = controller.session;
    final r = await _call('GET', '/v1/manage/rules/capabilities');
    if (controller.session != session ||
        controller.phase != NativeSessionPhase.signedIn ||
        r.status != 200 ||
        r.body.length > 1024) {
      throw StateError('Rules capability unavailable');
    }
    return r.body;
  }

  @override
  Future<String> readRules() async {
    final rows = <dynamic>[], seen = <String>{};
    String? cursor;
    for (var page = 0; page < 10; page++) {
      final r = await _call(
        'GET',
        '/v1/manage/entry/rules',
        query: cursor == null ? null : {'cursor': cursor},
      );
      if (r.status != 200 || r.body.length > 65536) {
        throw StateError('Rules unavailable');
      }
      final j = jsonDecode(r.body);
      if (j is! Map || j['rules'] is! List) throw const FormatException();
      rows.addAll(j['rules']);
      if (j['next'] == null) return jsonEncode({'rules': rows});
      final next = j['next'];
      if (next is! String ||
          !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(next) ||
          !seen.add(next)) {
        throw const FormatException();
      }
      cursor = next;
    }
    throw StateError('Too many rules to load safely');
  }

  @override
  Future<void> deleteRule(String ruleId) async {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(ruleId)) {
      throw const FormatException();
    }
    final r = await _call(
      'POST',
      '/v1/manage/entry/rule/delete',
      body: jsonEncode({'ruleId': ruleId}),
    );
    if (r.status != 200) throw StateError('Rule deletion unconfirmed');
  }

  @override
  Future<String> rulePrepare(String target) => rules!.prepare(target);
  @override
  Future<String> ruleConfirm() => rules!.confirm();
  @override
  Future<String> ruleReconcile() => rules!.reconcile();
  @override
  String get ruleState => rules?.state ?? 'idle';
  @override
  void ruleDismiss() => rules!.dismiss();

  NativeAssignmentDriver get _assignment {
    final a = assignment;
    if (a == null) throw StateError('Assignment unavailable');
    return a;
  }

  @override
  Future<String> assignmentPrepare(String target) =>
      _assignment.prepare(target);
  @override
  Future<String> assignmentConfirm() => _assignment.confirm();
  @override
  Future<String> assignmentReconcile() => _assignment.reconcile();
  @override
  String get assignmentState => assignment?.state ?? 'idle';
  @override
  void assignmentDismiss() => assignment?.dismiss();

  /// Device-key enrollment POSTs: only the five v8 paths with their exact key
  /// sets, no query, bearer from the session. Responses are small JSON objects
  /// (anything else becomes a null body). Unused until the flow is wired.
  Future<({int status, Map<String, dynamic>? body})> deviceKeyPost(
    String path,
    Map<String, dynamic> body,
  ) async {
    if (!deviceKeyRequestAllowed(path, body)) {
      throw StateError('Device-key request required');
    }
    final r = await _call('POST', path, body: jsonEncode(body));
    Map<String, dynamic>? parsed;
    try {
      final v = r.body.length <= 16384 ? jsonDecode(r.body) : null;
      if (v is Map<String, dynamic>) parsed = v;
    } on FormatException {
      parsed = null;
    }
    return (status: r.status, body: parsed);
  }

  /// Transfer finish is never auto-replayed after a 401 or lost reply. The
  /// saver owns the nonce/outcome recovery; export requires a new ceremony.
  Future<({int status, Map<String, dynamic>? body})> transferPost(
    String path,
    Map<String, dynamic> body, {
    bool Function()? current,
    Future<bool> Function()? verify,
  }) async {
    if (!transferRequestAllowed(path, body)) {
      throw StateError('Transfer request required');
    }
    return _nonReplayTransferPost(path, body, current: current, verify: verify);
  }

  /// Export has a distinct exact-shape allowlist. No automatic refresh/replay:
  /// a lost finish response always requires a new user-verifying ceremony.
  Future<({int status, Map<String, dynamic>? body})> exportPost(
    String path,
    Map<String, dynamic> body,
  ) async {
    if (!exportRequestAllowed(path, body)) {
      throw StateError('Export request required');
    }
    return _nonReplayTransferPost(path, body);
  }

  Future<({int status, Map<String, dynamic>? body})> _nonReplayTransferPost(
    String path,
    Map<String, dynamic> body, {
    bool Function()? current,
    Future<bool> Function()? verify,
  }) async {
    final identityEpoch = controller.identityEpoch;
    final deviceId = controller.session?.deviceId;
    if (current?.call() == false) return (status: 503, body: null);
    final token = await controller.accessToken();
    if (current?.call() == false ||
        controller.identityEpoch != identityEpoch ||
        controller.session?.deviceId != deviceId ||
        controller.phase != NativeSessionPhase.signedIn) {
      return (status: 503, body: null);
    }
    if (token == null) return (status: 401, body: null);
    if (verify != null && !await verify()) return (status: 503, body: null);
    if (current?.call() == false) return (status: 503, body: null);
    final response = await _request(
      'POST',
      path,
      body: jsonEncode(body),
      bearer: token,
    );
    if (verify != null && !await verify()) return (status: 503, body: null);
    if (current?.call() == false ||
        controller.identityEpoch != identityEpoch ||
        controller.session?.deviceId != deviceId ||
        controller.phase != NativeSessionPhase.signedIn) {
      return (status: 503, body: null);
    }
    Map<String, dynamic>? parsed;
    try {
      final v = utf8.encode(response.body).length <= 1048576
          ? jsonDecode(response.body)
          : null;
      if (v is Map<String, dynamic>) parsed = v;
    } on FormatException {
      parsed = null;
    }
    return (status: response.status, body: parsed);
  }

  /// Sharing writes are never replayed. Identity is captured before token await.
  Future<SessionResponse> sharingPost(
    String path,
    Map<String, Object?> body,
  ) async {
    if (!BoundSharingTransport.paths.contains(path)) {
      throw StateError('Sharing request required');
    }
    final epoch = controller.identityEpoch,
        device = controller.session?.deviceId;
    bool valid() =>
        controller.identityEpoch == epoch &&
        controller.session?.deviceId == device &&
        controller.phase == NativeSessionPhase.signedIn;
    final token = await controller.accessToken();
    if (!valid()) return const SessionResponse(503, '{}');
    if (token == null) return const SessionResponse(401, '{}');
    final r = await _request(
      'POST',
      path,
      body: jsonEncode(body),
      bearer: token,
    );
    return valid() ? r : const SessionResponse(503, '{}');
  }

  /// Enrollment only. The signed snapshot/batch adapter has its own exact wire
  /// validator and cannot widen this allowlist through a route suffix.
  Future<({int status, Map<String, dynamic>? body})> seedEnrollmentPost(
    String path,
    Map<String, dynamic> body,
  ) async {
    if (!path.startsWith(seedSyncBase) ||
        !seedSyncRequestAllowed(path.substring(seedSyncBase.length), body)) {
      throw StateError('Seed enrollment request required');
    }
    final r = await _call('POST', path, body: jsonEncode(body));
    Map<String, dynamic>? parsed;
    try {
      final v = utf8.encode(r.body).length <= 16384 ? jsonDecode(r.body) : null;
      if (v is Map<String, dynamic>) parsed = v;
    } on FormatException {
      parsed = null;
    }
    return (status: r.status, body: parsed);
  }

  /// Upload a signed notice made by the old enrollment before local OFF.
  /// Nothing here can generate a signature or revoke by session alone.
  Future<SessionResponse> reportOfflineDisabled(
    SeedDisableNotice notice,
    bool Function() current,
  ) => _call(
    'POST',
    '/v1/manage/seed-sync/report-disabled',
    body: jsonEncode({
      'keyId': notice.keyId,
      'installId': notice.installId,
      'generation': notice.generation,
      'signature': notice.signature,
    }),
    canDispatch: current,
  );

  /// Offline metadata edit upload: exactly one POST path, bearer from the
  /// session, raw reply returned for the strict transport to validate.
  Future<WorkspaceMetadataReply> workspaceMetadataPost(
    String path,
    Map<String, Object?> body, {
    bool Function()? current,
    Future<bool> Function()? verify,
  }) async {
    if (path != WorkspaceMetadataTransport.path) {
      throw StateError('Unsupported workspace request');
    }
    final r = await _call(
      'POST',
      path,
      body: jsonEncode(body),
      canDispatch: current,
      verify: verify,
    );
    if (current?.call() == false) {
      return const WorkspaceMetadataReply(409, '{}');
    }
    return WorkspaceMetadataReply(r.status, r.body);
  }

  /// Authenticated workspace bootstrap read: one fixed GET path.
  Future<WorkspaceMetadataReply> workspaceBootstrapGet(
    String path, {
    Future<bool> Function()? verify,
  }) async {
    if (path != WorkspaceBootstrap.path) {
      throw StateError('Unsupported workspace request');
    }
    return _workspaceScopedGet(path, verify: verify);
  }

  /// A scoped, live-only organization read for resolving queued conflicts.
  Future<WorkspaceMetadataReply> workspaceOrganizationGet({
    Future<bool> Function()? verify,
  }) => _workspaceScopedGet('/v1/manage/organization', verify: verify);

  Future<WorkspaceMetadataReply> _workspaceScopedGet(
    String path, {
    Future<bool> Function()? verify,
  }) async {
    final scope = organizationReadScope?.call();
    final identity = controller.identityEpoch;
    bool current() =>
        scope?.current() == true &&
        controller.identityEpoch == identity &&
        status == 'restored';
    if (!current()) return const WorkspaceMetadataReply(409, '{}');
    final reply = await _call(
      'GET',
      path,
      canDispatch: current,
      verify: verify,
    );
    return current()
        ? WorkspaceMetadataReply(reply.status, reply.body)
        : const WorkspaceMetadataReply(409, '{}');
  }

  Future<({int status, Map<String, dynamic>? body})> seedPullPost(
    String path,
    Map<String, dynamic> body,
  ) async {
    if (!path.startsWith(seedSyncPullBase) ||
        !seedSyncPullRequestAllowed(
          path.substring(seedSyncPullBase.length),
          body,
        )) {
      throw StateError('Signed seed pull request required');
    }
    final r = await _call('POST', path, body: jsonEncode(body));
    Map<String, dynamic>? parsed;
    try {
      final v = utf8.encode(r.body).length <= 262144
          ? jsonDecode(r.body)
          : null;
      if (v is Map<String, dynamic>) parsed = v;
    } on FormatException {
      parsed = null;
    }
    return (status: r.status, body: parsed);
  }

  @override
  Future<SessionResponse> read(String path) {
    if (!_reads.contains(path)) throw StateError('Read path required');
    return _call('GET', path);
  }

  /// Which areas moved since the versions this device holds (app#725). One row
  /// lookup per area on the server, so a resume can ask before reading
  /// anything. A failure here is the caller's cue to do the full read.
  @override
  Future<SessionResponse> readVersions(WorkspaceAreaVersions held) => _call(
    'GET',
    '/v1/manage/versions',
    query: {
      for (final name in workspaceAreaNames)
        name: '${switch (name) {
          'entries' => held.entries,
          'organization' => held.organization,
          'sources' => held.sources,
          _ => held.account,
        }}',
    },
  );

  @override
  Future<SessionResponse> readSuccessorSnapshot(
    String path,
    bool Function() canDispatch,
  ) {
    if (!const {
      '/v1/manage/session',
      '/v1/manage/entries',
      '/v1/manage/active-codes',
      '/v1/manage/sources',
      '/v1/manage/unassigned',
    }.contains(path)) {
      throw StateError('Snapshot read path required');
    }
    return _call('GET', path, canDispatch: canDispatch);
  }

  @override
  Future<SessionResponse> writeTagsOnce(String body) async {
    if (utf8.encode(body).length > 131072) {
      return const SessionResponse(413, '{}');
    }
    final local = captureLocalWorkspace?.call();
    final epoch = controller.identityEpoch;
    bool current() => epoch == controller.identityEpoch;
    Future<SessionResponse> offline() async {
      if (!await _verifyLocalWorkspace(local) ||
          local?.current() == false ||
          !current() ||
          controller.phase == NativeSessionPhase.signedOut ||
          controller.phase == NativeSessionPhase.signInRequired) {
        return const SessionResponse(401, '{}');
      }
      return (offlineOrganizationSave?.call(body) ?? false)
          ? const QueuedTagWriteResponse()
          : const SessionResponse(422, '{}');
    }

    final token = await controller.accessToken();
    if (!current()) return const SessionResponse(401, '{}');
    if (token == null) {
      return controller.phase == NativeSessionPhase.offline
          ? offline()
          : const SessionResponse(401, '{}');
    }
    try {
      final result = await _request(
        'PUT',
        '/v1/manage/organization',
        body: body,
        bearer: token,
      );
      return current() ? result : const SessionResponse(401, '{}');
    } on RequestNotDispatched {
      return offline();
    }
  }

  @override
  Future<SessionResponse> organize(String method, String body) async {
    if (!{'GET', 'PUT'}.contains(method) ||
        utf8.encode(body).length > 131072 ||
        (method == 'GET' && body.isNotEmpty)) {
      throw StateError('Organization request required');
    }
    final local = captureLocalWorkspace?.call();
    final identity = controller.identityEpoch;
    final readScope = method == 'GET' ? organizationReadScope?.call() : null;
    bool current() =>
        identity == controller.identityEpoch && readScope?.current() != false;
    bool canReadLive() => current() && status == 'restored';
    SessionResponse r;
    var unreachable = false;
    try {
      r = await _call(
        method,
        '/v1/manage/organization',
        body: method == 'PUT' ? body : null,
        canDispatch: method == 'GET' ? canReadLive : null,
      );
      unreachable = r.status >= 500;
    } on StateError {
      rethrow;
    } catch (_) {
      unreachable = true;
      r = _paused;
    }
    if (method == 'GET' && !canReadLive()) {
      // An earlier owner or lock generation cannot update or read the cache.
      return const SessionResponse(409, '{}');
    }
    if (unreachable) {
      // The server cannot be reached: the same screen keeps working from the
      // copy saved on this device, and a pin or tag change waits in the queue.
      if (method == 'GET') {
        final saved =
            await _verifyLocalWorkspace(local) &&
                local?.current() != false &&
                current()
            ? readScope?.cached()
            : null;
        if (saved != null) return CachedOrganizationResponse(saved);
      } else if (await _verifyLocalWorkspace(local) &&
          local?.current() != false &&
          current() &&
          (offlineOrganizationSave?.call(body) ?? false)) {
        return const SessionResponse(200, '{"ok":true}');
      }
      return r;
    }
    if (method == 'GET' &&
        r.status == 200 &&
        await _verifyLocalWorkspace(local) &&
        local?.current() != false &&
        current()) {
      readScope?.observe(r.body);
    }
    return r;
  }

  /// Keeps a key added in the regular form when the server cannot be reached.
  /// Returns the new entry id, or null when it could not be kept.
  Future<String?> Function(
    String label,
    String account,
    String secret,
    String? catalogId,
  )?
  offlineAddTotp;

  /// Cache callbacks bound to the owner, admission, and lock at GET start.
  ({
    bool Function() current,
    String? Function() cached,
    void Function(String) observe,
  })?
  Function()?
  organizationReadScope;

  /// Keeps a pins and tags save for later when the server cannot be reached.
  bool Function(String body)? offlineOrganizationSave;

  @override
  Future<SessionResponse> copied(String entryId, int createdAt) {
    if (entryId.isEmpty || entryId.length > 256) {
      throw StateError('Copy receipt required');
    }
    final r = Random.secure();
    final receipt = base64Url
        .encode(List.generate(18, (_) => r.nextInt(256)))
        .replaceAll('=', '');
    return _call(
      'POST',
      '/v1/manage/organization-copy',
      body: jsonEncode({
        'entryId': entryId,
        'receiptId': receipt,
        'createdAt': createdAt,
      }),
    );
  }

  @override
  Future<SessionResponse> totpBatch(
    List<String> entryIds, {
    required int windowSeconds,
  }) => totpBatchFrom(entryIds, windowSeconds: windowSeconds, fromSeconds: 0);

  @override
  Future<SessionResponse> totpBatchFrom(
    List<String> entryIds, {
    required int windowSeconds,
    required int fromSeconds,
  }) async {
    final local = localTotpBatch;
    LocalTotpBatchResponse? result;
    if (local != null) {
      try {
        result = await local(entryIds, windowSeconds, fromSeconds);
      } catch (_) {}
    }
    if (result != null && !result.blocked) {
      // When every key is stored here the codes never need the server.
      final doc = jsonDecode(result.body) as Map<String, dynamic>;
      if ((doc['omitted'] as List).isEmpty) return result;
      SessionResponse? failed;
      try {
        final r = await _totpBatchServer(
          entryIds,
          windowSeconds: windowSeconds,
          fromSeconds: fromSeconds,
        );
        if (r.status == 200) return r;
        failed = r;
      } catch (_) {}
      return result.blocked
          ? failed ?? const SessionResponse(503, '{}')
          : result;
    }
    return _totpBatchServer(
      entryIds,
      windowSeconds: windowSeconds,
      fromSeconds: fromSeconds,
    );
  }

  /// Codes from keys stored on this device (batch document), or null.
  Future<LocalTotpBatchResponse?> Function(
    List<String> ids,
    int windowSeconds,
    int fromSeconds,
  )?
  localTotpBatch;

  Future<SessionResponse> _totpBatchServer(
    List<String> entryIds, {
    required int windowSeconds,
    required int fromSeconds,
  }) {
    if (entryIds.isEmpty ||
        entryIds.length > 49 ||
        entryIds.toSet().length != entryIds.length ||
        entryIds.any(
          (e) =>
              e.isEmpty ||
              e.length > 64 ||
              RegExp(r'[\x00-\x20\x7f]').hasMatch(e),
        ) ||
        windowSeconds < 1 ||
        windowSeconds > 600 ||
        fromSeconds < 0 ||
        fromSeconds > 60) {
      throw ArgumentError('Invalid batch request');
    }
    final query = Uri(
      queryParameters: {
        'entry': entryIds,
        'window': '$windowSeconds',
        if (fromSeconds > 0) 'from': '$fromSeconds',
      },
    ).query;
    return _call('GET', '/v1/manage/totp-codes?$query');
  }

  @override
  Future<SessionResponse> totpCode(String entryId) =>
      _call('GET', '/v1/manage/totp-code', query: {'entry': entryId});

  // ---- Passkey creation (same URLs and bodies as tool/session-bootstrap.js).
  // Nothing here is a completed enrollment until the server answers 200.

  bool _finishSent = false;

  bool get _canCreate => creation?.available ?? false;

  /// The one-time Google enrollment grant, only while it is fresh.
  String? get _freshGrant {
    final s = controller.session;
    final at = s?.grantAtMs;
    if (s?.enrollGrant == null || at == null) return null;
    return _now() - at < 110000 ? s!.enrollGrant : null;
  }

  @override
  bool get firstPasskeyAvailable => _canCreate && _freshGrant != null;

  Future<Map<String, dynamic>> _json(SessionResponse r) async {
    if (r.status != 200) throw ClientFailure(r.status);
    final b = jsonDecode(r.body);
    if (b is! Map<String, dynamic>) throw StateError('Invalid response');
    return b;
  }

  Future<void> _createAndFinish({
    required Map<String, dynamic> begin,
    required bool first,
    required String finishPath,
    required Map<String, String> headers,
  }) async {
    final source = creation!;
    final request = passkeyCreationRequestJson(
      begin,
      nowMs: _now(),
      first: first,
    );
    final raw = await source.create(request);
    if (raw == null) throw StateError('Passkey setup cancelled');
    _finishSent = true;
    final done = await _call(
      'POST',
      finishPath,
      body: jsonEncode({
        'token': begin['token'],
        'response': passkeyRegistrationBody(raw),
      }),
      headers: headers,
    );
    if (done.status != 200) throw ClientFailure(done.status);
    final d = jsonDecode(done.body);
    if (d is! Map || d['status'] != 'registered') {
      throw StateError('Passkey setup was not confirmed.');
    }
  }

  @override
  Future<void> firstPasskey() async {
    final grant = _freshGrant;
    if (!_canCreate || grant == null) {
      throw StateError('Sign in with Google again to add your first passkey.');
    }
    final h = {'X-OTPanda-Enrollment': grant};
    final begin = await _json(
      await _call(
        'POST',
        '/v1/manage/first-passkey/begin',
        body: '{}',
        headers: h,
      ),
    );
    try {
      await _createAndFinish(
        begin: begin,
        first: true,
        finishPath: '/v1/manage/first-passkey/finish',
        headers: h,
      );
    } finally {
      // The one-time grant is spent once finish was sent (the server consumes
      // it on finish). A cancel before finish keeps it.
      if (_finishSent) controller.consumeEnrollGrant();
      _finishSent = false;
    }
  }

  @override
  Future<void> addPasskey() async {
    final get = passkeys;
    if (!_canCreate || get == null || !get.available) {
      throw StateError('Passkeys are not available on this device.');
    }
    final v = await _json(
      await _call('POST', '/v1/manage/passkey/add/verify-begin', body: '{}'),
    );
    final request = passkeyRequestJson(v, nowMs: _now());
    final assertion = await get.get(request);
    if (assertion == null) throw StateError('Passkey verification cancelled');
    final g = await _json(
      await _call(
        'POST',
        '/v1/manage/passkey/add/verify-finish',
        body: jsonEncode({
          'token': v['token'],
          'response': passkeyAssertionBody(assertion),
        }),
      ),
    );
    final gt = g['token'], exp = g['expiresAt'];
    final now = _now();
    if (gt is! String ||
        !RegExp(r'^otpda_[A-Za-z0-9_-]{55}$').hasMatch(gt) ||
        exp is! int ||
        exp <= now ||
        exp > now + 120000) {
      throw StateError('Invalid authorization');
    }
    final h = {'X-OTPanda-Enrollment': gt};
    final begin = await _json(
      await _call(
        'POST',
        '/v1/manage/passkey/add/register-begin',
        body: '{}',
        headers: h,
      ),
    );
    await _createAndFinish(
      begin: begin,
      first: false,
      finishPath: '/v1/manage/passkey/add/register-finish',
      headers: h,
    );
  }

  /// Adding only adds data, so a signed-in session adds an account directly:
  /// no passkey step. Reading, export, sharing and deletion keep theirs.
  @override
  Future<String> addTotp(
    String label,
    String account,
    String secret, {
    String? catalogId,
  }) async {
    if (label.trim().isEmpty ||
        label.length > 120 ||
        account.length > 120 ||
        secret.length > 2048) {
      throw StateError('Invalid authenticator details');
    }
    final local = captureLocalWorkspace?.call();
    SessionResponse done;
    try {
      done = await _call(
        'POST',
        '/v1/manage/totp',
        body: jsonEncode({
          'label': label,
          'account': account,
          'secret': secret,
          'catalogId': ?catalogId,
        }),
      );
    } on StateError {
      rethrow;
    } catch (_) {
      done = _paused;
    }
    if (identical(done, _paused) &&
        await _verifyLocalWorkspace(local) &&
        local?.current() != false) {
      // The server cannot be reached: the key is saved on this device and the
      // server part waits in the queue.
      final id = await offlineAddTotp?.call(label, account, secret, catalogId);
      if (id != null) return id;
    }
    if (done.status != 201 && done.status != 200) {
      throw ClientFailure(done.status);
    }
    final r = jsonDecode(done.body);
    final id = r is Map ? r['entryId'] : null;
    if (id is! String || id.isEmpty || id.length > 256) {
      throw StateError('Invalid result');
    }
    return id;
  }
}

/// The server could not be reached (network failure or 5xx). Only this case
/// may be kept as an offline edit; a refusal is never queued.
final class _EntryEditUnreachable implements Exception {
  const _EntryEditUnreachable();
}
