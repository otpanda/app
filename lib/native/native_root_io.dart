import 'dart:async';

import '../transfer/android_export_saver.dart';
import 'foreground_settle.dart';
import '../transfer/native_export_flow.dart';
import '../sharing_contract.dart';
import '../sharing_transport.dart';
import '../transfer/owner_bound_import_coordinator.dart';
import '../transfer/android_import_picker.dart';
import '../import_recovery_journal.dart';
import '../transfer/verified_import_flow.dart';
import 'native_rule.dart';
import '../recently_deleted.dart';

import 'dart:convert';

import '../offline_totp/android_seed_custody.dart';
import '../offline_totp/seed_install_id.dart';
import '../offline_totp/seed_install_id_channel.dart';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart' show Listenable, kDebugMode;

import '../offline_totp/android_wrapping_key_store.dart';
import '../offline_totp/native_offline_workspace_runtime.dart';
import 'native_workspace_admission.dart';
import 'native_admission_handoff.dart';
import 'native_workspace_coordinator.dart';
import '../read_workspace_controller.dart';
import 'native_workspace_sync_mount.dart';
import 'native_offline_enrollment.dart';
import '../offline_totp/seed_disable_reporter.dart';
import '../offline_totp/seed_sync_coordinator.dart';
import '../offline_totp/seed_sync_http.dart';
import 'native_offline_setting.dart';
import 'offline_setup_progress.dart';
import 'offline_setup_request.dart';
import '../offline_totp/seed_sync_channel.dart';
import '../offline_totp/seed_enrollment_coordinator.dart';
import '../offline_totp/seed_enrollment_http.dart';
import '../offline_totp/seed_status_channel.dart';
import '../offline_totp/seed_status_coordinator.dart';
import '../offline_totp/seed_status_http.dart';

import 'dart:io' show Platform;

import 'desktop_platform.dart';
import 'native_desktop_root.dart';
import 'native_platform_browser.dart';

import 'package:material_ui/material_ui.dart';

import '../app_theme.dart';
import '../theme_controller.dart';
import '../browser_account_page.dart';
import '../local_codes_display.dart';
import '../browser_session_contract.dart'
    show ScopedSignOutResult, SettingsDeviceSignOutTarget;
import '../phone_signin_requester_page.dart';
import '../phone_signin_instant_scanner.dart';
import '../client_second_factor_pending.dart';
import 'native_phone_requester.dart';
import 'native_phone_approver.dart';
import 'native_realtime.dart';
import 'android_adapters.dart';
import 'android_logout_journal.dart';
import 'android_logout_fixture_http.dart';
import 'native_logout_recovery.dart';
import 'native_assignment.dart';
import 'native_bridge.dart';
import 'native_app.dart';
import 'native_app_lock.dart';
import 'native_local_lock_recovery.dart';
import 'native_local_lock_session.dart';
import 'native_navigation.dart';
import 'page_links.dart';
import 'native_auth.dart';
import 'native_device_proof.dart';
import 'native_device_startup.dart';
import 'native_devices.dart';
import 'native_add_device.dart';
import 'native_handoff.dart';
import 'native_passkey.dart';
import 'native_session.dart';

/// The protected journal path retires a mounted workspace registration. With no
/// mounted offline workspace there is nothing for it to retire, and it answers
/// unconfirmed without ever reaching the server, so a regular Android install
/// keeps the ordinary sign-out it has always used.
bool usesProtectedSettingsSignOut({
  required bool protectedLogoutActive,
  required bool hasWorkspaceScope,
}) => protectedLogoutActive && hasWorkspaceScope;

/// Native sign-in, entry editing and settings are supported product behavior.
/// They do not depend on opt-in build flags. Device enrollment/step-up remains
/// separately gated until its independent qualification is complete.
// Staging switch until the matching server seed-sync routes are deployed and
// authenticated enrollment is qualified. Local cold storage has its own host.

typedef _EnrollmentBindingAttempt = ({
  int identity,
  String lock,
  NativeSession session,
  NativeWorkspaceScope scope,
});

const String apiOrigin = String.fromEnvironment(
  'OTPANDA_API_ORIGIN',
  defaultValue: 'https://otpanda-api.abrahammurciano.workers.dev',
);

/// Root file boundary: a document selected across an identity/lock change is
/// discarded before parsing. The picker itself carries no authority.
///
/// [settle] waits (bounded) for Flutter to report `resumed` before the final
/// [current] check: the system picker returns its result before the activity's
/// onResume reaches Dart, so an immediate check would still see the app as
/// backgrounded and drop a good document every time. Export already waits this
/// way (see exportCurrent); import now does too.
@visibleForTesting
Future<String?> guardedImportFile({
  required Future<bool> Function() current,
  required Future<String?> Function() pick,
  Future<bool> Function()? settle,
}) async {
  if (!await current()) return null;
  final text = await pick();
  if (text == null) return null;
  await settle?.call();
  return await current() ? text : null;
}

Widget buildNativeRoot() {
  _logoutQualificationEnabled(); // an explicit invalid fixture configuration is an error
  if (!Platform.isAndroid) {
    final os = Platform.isLinux
        ? DesktopOs.linux
        : Platform.isMacOS
        ? DesktopOs.macos
        : Platform.isWindows
        ? DesktopOs.windows
        : null;
    // iOS and Fuchsia have no shared shell target: keep the browser launcher.
    return os == null
        ? const NativePlatformBrowserApp()
        : buildDesktopRoot(os: os);
  }
  final google = AndroidGoogleSource();
  return _Boot(google: google);
}

/// Android composition seam for widget qualification. Production always uses
/// [buildNativeRoot] and the real session, bearer transport and Android channels.
@visibleForTesting
Widget buildAndroidNativeRootForTest({
  required NativeSessionController session,
  required BearerRequest request,
  JsonPost? phonePost,
  RealtimeConnector? phoneConnect,
  RealtimeConnector? realtimeConnector,
  LocalLockController? localLock,
  int Function()? workspaceClock,
}) => _Boot(
  google: AndroidGoogleSource(),
  sessionOverride: session,
  requestOverride: request,
  phonePostOverride: phonePost,
  phoneConnectOverride: phoneConnect,
  realtimeOverride: realtimeConnector,
  localLockOverride: localLock,
  workspaceClock: workspaceClock,
);

/// Installed localhost fixture only. Substitute the disposable passkey
/// provider; app navigation, auth, admission, Keystore and SQLCipher are real.
@visibleForTesting
Widget buildAndroidLogoutQualificationRoot(
  PasskeyAssertionSource fixturePasskey, {
  PasskeyAssertionSource? fixtureSignInPasskey,
  bool holdFixtureWriterClose = false,
  bool holdFixtureGrantedSuccessorStage = false,
}) {
  if (!_logoutQualificationEnabled()) {
    throw StateError('Local Android qualification only');
  }
  return _Boot(
    google: AndroidGoogleSource(),
    fixtureSeedPasskey: fixturePasskey,
    fixtureSignInPasskey: fixtureSignInPasskey,
    holdFixtureWriterClose: holdFixtureWriterClose,
    holdFixtureGrantedSuccessorStage: holdFixtureGrantedSuccessorStage,
  );
}

bool _logoutQualificationEnabled() {
  if (!const bool.fromEnvironment('OTPANDA_LOGOUT_QUALIFICATION')) return false;
  if (!Platform.isAndroid ||
      !kDebugMode ||
      !const bool.fromEnvironment('OTPANDA_LOGOUT_NETWORK_ISOLATED')) {
    throw StateError('Installed logout qualification is not isolated');
  }
  AndroidLogoutFixtureHttp.requireLoopback(apiOrigin);
  return true;
}

class _Boot extends StatefulWidget {
  const _Boot({
    required this.google,
    this.sessionOverride,
    this.requestOverride,
    this.phonePostOverride,
    this.phoneConnectOverride,
    this.realtimeOverride,
    this.localLockOverride,
    this.workspaceClock,
    this.fixtureSeedPasskey,
    this.fixtureSignInPasskey,
    this.holdFixtureWriterClose = false,
    this.holdFixtureGrantedSuccessorStage = false,
  });
  final AndroidGoogleSource google;
  final NativeSessionController? sessionOverride;
  final BearerRequest? requestOverride;
  final JsonPost? phonePostOverride;
  final RealtimeConnector? phoneConnectOverride;

  /// Test seam for the main realtime socket; production passes null.
  final RealtimeConnector? realtimeOverride;
  final LocalLockController? localLockOverride;
  final int Function()? workspaceClock;
  final PasskeyAssertionSource? fixtureSeedPasskey;
  final PasskeyAssertionSource? fixtureSignInPasskey;
  final bool holdFixtureWriterClose;
  final bool holdFixtureGrantedSuccessorStage;
  @override
  State<_Boot> createState() => _BootState();
}

typedef _OfflineSettingScope = ({
  int identity,
  String lock,
  String owner,
  String install,
  int epoch,
  String namespace,
  String path,
});

final _androidBootReady = NotifierProvider<_AndroidBootReady, bool>(
  _AndroidBootReady.new,
);

final class _AndroidBootReady extends Notifier<bool> {
  @override
  bool build() => false;
  void reveal() => state = true;
}

typedef _AndroidWorkspaceChrome = ({
  bool hasSessionIdentity,
  (int, String) routeBinding,
  (int, String, String?) offlineSettingBinding,
});

typedef _AndroidRouteSource = ({
  Listenable changes,
  _AndroidWorkspaceChrome Function() read,
});
final _androidRouteSource = Provider<_AndroidRouteSource>(
  (ref) => throw StateError('Android root scope required'),
  dependencies: const [],
);
final _androidWorkspaceChrome = Provider<_AndroidWorkspaceChrome>((ref) {
  final source = ref.watch(_androidRouteSource);
  // Invalidate the private snapshot immediately; arrange widget paints
  // separately. A parent render in this frame still reads the exact binding.
  void changed() {
    if (ref.mounted) ref.invalidateSelf();
  }

  source.changes.addListener(changed);
  ref.onDispose(() => source.changes.removeListener(changed));
  return source.read();
}, dependencies: [_androidRouteSource]);

class _BootState extends State<_Boot> with WidgetsBindingObserver {
  late final NativeSessionController controller;

  /// The root disposes the controller only when it built it; an override
  /// passed by a test or an embedder belongs to its caller.
  late final bool _ownsController = widget.sessionOverride == null;
  late final NativeSessionBridge bridge;
  late final NativeWorkspaceCoordinator workspace;
  late final NativeOfflineWorkspaceRuntime offlineRuntime;
  late final NativeWorkspaceSyncMount workspaceSync;

  /// Total queued pin/tag edits the server proved irreconcilable; the page
  /// warns when it grows.
  final ValueNotifier<int> _organizationRollbacks = ValueNotifier(0);

  /// Bumped when a sync pass finds the offline queue unreadable. Nothing is
  /// dropped in that case; the owner is told the changes are still waiting.
  final ValueNotifier<int> _queueUnreadable = ValueNotifier(0);
  final _reconciledOrganization =
      ValueNotifier<({String owner, Object scope, String body})?>(null);
  final _admissionQueue = NativeAdmissionQueue();
  bool Function()? _queuedLocalOffRead;
  late final NativeOfflineEnrollment offlineEnrollment;
  late final SeedStatusCoordinator offlineStatus;
  late final SeedDisableReporter offlineDisableReporter;
  final _offlineReportAcknowledged = ValueNotifier(0);

  /// Bumped once each time a setup finishes. The sessions list reads whether
  /// this device works offline from the server, and the server only knows after
  /// the setup's publish has landed: enrollment notifications come too early,
  /// which is why the tag used to appear only after leaving and returning.
  final _offlineSetupSettled = ValueNotifier(0);
  late final Listenable _recoveryRefresh = Listenable.merge([
    offlineEnrollment,
    _offlineReportAcknowledged,
    _offlineSetupSettled,
  ]);
  late final SeedSyncCoordinator offlinePull;

  /// One setup's progress, shared by the settings row, the setup dialog and the
  /// Codes page card. Announced only once a run has something to do, so a pull
  /// with nothing to fetch never flashes a card.
  final offlineSetupProgress = OfflineSetupProgressSource();
  bool _pulling = false;

  /// True once this pull had something to do and announced it, so a pull with
  /// nothing to fetch never flashes a card or a dialog.
  bool _setupAnnounced = false;

  /// The user's request for this pull, taken before the source is reset.
  bool _setupExpected = false;

  /// A pull that arrived while another was running and that the user's request
  /// is still waiting on. The running pull is not the answer to a request made
  /// after it started, so the pull runs once more when it ends.
  bool _pullQueued = false;
  static const _requestLedger = OfflineSetupRequestLedger();
  void _setupStage(SeedSyncStage stage, int? codes) {
    final count = codes ?? 0;
    if (!_setupAnnounced) {
      if (count == 0 && stage != SeedSyncStage.saving) return;
      _setupAnnounced = true;
      offlineSetupProgress.begin(expectedByUser: _setupExpected);
    }
    switch (stage) {
      case SeedSyncStage.listing:
        offlineSetupProgress.listing(count);
      case SeedSyncStage.downloading:
        offlineSetupProgress.downloading(count);
      case SeedSyncStage.saving:
        offlineSetupProgress.saving(count);
      case SeedSyncStage.waiting:
        offlineSetupProgress.waiting();
    }
  }

  Future<void> _pullOfflineCodes() async {
    _setupExpected = false;
    final seenRequest = offlineSetupProgress.requestId;
    final scope = workspace.scope;
    // Every one of these refusals is silent, and a silent refusal here is
    // exactly what "codes aren't ready on this device" looks like from outside:
    // the key is enrolled, the server has the codes, and the device never asks.
    // Name the reason so a device run says which guard stopped it.
    if (_pulling) {
      // Never swallow the user's request: a tap that lands on a routine pull
      // must still get its setup, so run once more when that pull ends.
      if (offlineSetupProgress.pending) _pullQueued = true;
      debugPrint('otpanda: offline pull skipped: already pulling');
      return;
    }
    // Never pull while an enrollment is still in flight: the server has not
    // enrolled this device yet, so the snapshot proof comes back NOT_ENROLLED
    // and a manual enable looks like it did nothing. The enrollment's own
    // confirmation pulls as soon as it lands.
    if (offlineEnrollment.busy || !offlineEnrollment.confirmed) {
      debugPrint(
        'otpanda: offline pull skipped: enrollment busy=${offlineEnrollment.busy} confirmed=${offlineEnrollment.confirmed}',
      );
      return;
    }
    if (workspace.uploadOnly) {
      debugPrint('otpanda: offline pull skipped: workspace is upload-only');
      return;
    }
    if (scope == null) {
      debugPrint('otpanda: offline pull skipped: no workspace scope');
      return;
    }
    if (!await _currentOfflineOwner(scope.owner)) {
      debugPrint('otpanda: offline pull skipped: not the current owner');
      return;
    }
    _pulling = true;
    // Take the user's request first: reset() would clear it, and then the
    // dialog they asked for would never open.
    _setupExpected = offlineSetupProgress.takeExpectation();
    if (!offlineSetupProgress.running) offlineSetupProgress.reset();
    _setupAnnounced = false;
    if (_setupExpected) {
      // A setup the user started always shows its progress, even when this
      // device already holds every code and the pull has nothing to fetch: he
      // tapped the switch and gets the dialog he asked for, then it finishes.
      // A routine pull announces nothing this way, so it stays invisible.
      _setupAnnounced = true;
      offlineSetupProgress.begin(expectedByUser: true);
    }
    try {
      final result = await offlinePull.sync(
        SeedSyncScope(
          owner: scope.owner,
          installId: scope.install,
          epoch: scope.epoch,
          deviceId: controller.session?.deviceId,
        ),
      );
      if (_setupAnnounced) {
        // The outcome decides first: a cancel that landed after the last
        // between-steps check (or during the publish) did not stop anything, so
        // it must not claim that nothing was saved.
        if (result.outcome == SeedSyncOutcome.synced ||
            result.outcome == SeedSyncOutcome.emptyOwner) {
          offlineSetupProgress.finish();
          // The publish has landed, so the server can now say this device works
          // offline. Tell the sessions list to read it again.
          _offlineSetupSettled.value++;
        } else if (offlineSetupProgress.cancelRequested) {
          offlineSetupProgress.cancel();
        } else if (result.outcome == SeedSyncOutcome.rateLimited) {
          // Pacing, not a failure: the server asked us to slow down and the run
          // ran out of its wait budget. Nothing was saved and nothing was lost.
          offlineSetupProgress.fail(
            'Offline setup paused. Try again in a minute.',
          );
        } else {
          offlineSetupProgress.fail(
            'Offline setup did not finish. Try again when connected.',
          );
        }
      }
      // The outcome is the only thing that says whether the codes landed; a
      // pull that fails before its first request looks identical to one that
      // found nothing to do unless it is named here.
      debugPrint('otpanda: offline pull outcome: ${result.outcome.name}');
      await offlineRuntime.refreshLocalCodes();
    } catch (e) {
      debugPrint('otpanda: offline pull failed: $e');
      // A setup that announced must never be left running with a dialog the
      // user cannot finish: say it did not finish instead of spinning.
      if (_setupAnnounced) {
        offlineSetupProgress.fail(
          'Offline setup did not finish. Try again when connected.',
        );
      }
      rethrow;
    } finally {
      _pulling = false;
      // Only the pull that is the answer to the user's request may drop it.
      // A routine pull already in flight when they tapped must leave it alone:
      // clearing it there is what made a manual enable lose its dialog and fall
      // back to the off switch on a1.46.
      if (_requestLedger.pullMayDropRequest(
        running: offlineSetupProgress.running,
        tookRequest: _setupExpected,
        announced: _setupAnnounced,
        seenRequestId: seenRequest,
        currentRequestId: offlineSetupProgress.requestId,
      )) {
        offlineSetupProgress.clearExpectation();
      }
      _setupExpected = false;
      if (_pullQueued) {
        _pullQueued = false;
        unawaited(_pullOfflineCodes());
      }
    }
  }

  _EnrollmentBindingAttempt? _enrollmentBindingAttempt;
  _EnrollmentBindingAttempt? _queuedEnrollmentBinding;

  bool _canRecheckEnrollmentBinding(_EnrollmentBindingAttempt attempt) {
    final scope = attempt.scope;
    return mounted &&
        _onlineOwner == scope.owner &&
        controller.identityEpoch == attempt.identity &&
        identical(controller.session, attempt.session) &&
        controller.phase == NativeSessionPhase.signedIn &&
        localLock.lockGeneration == attempt.lock &&
        offlineEnrollment.owner == scope.owner &&
        offlineEnrollment.confirmed &&
        offlineEnrollment.enabled &&
        !offlineEnrollment.busy &&
        !offlineEnrollment.eraseUnknown &&
        offlineRuntime.canPresentOrEdit &&
        !identical(_boundOffScope, scope) &&
        (!_protectedLogoutActive ||
            (_protectedBootSettled && !controller.protectedLogoutBlocking)) &&
        _offScopeCurrent(scope);
  }

  Future<String?> _readAuthenticatedWorkspaceSession(
    String owner,
    bool Function() current,
  ) async {
    if (!current()) return null;
    final binding = await bridge.read('/v1/manage/session?view=cache-v1');
    if (binding.status != 200 || !current()) return null;
    final record = jsonDecode(binding.body);
    return record is Map &&
            record['ownerId'] == owner &&
            record['sessionId'] is String
        ? record['sessionId'] as String
        : null;
  }

  void _finishWorkspaceAdmission({
    bool retryLogin = false,
    bool retryInvalidatedLifecycle = false,
  }) {
    final retryLifecycle = _admissionQueue.finish(
      leaseInvalidated: retryInvalidatedLifecycle,
    );
    final localOffRead = _queuedLocalOffRead;
    _queuedLocalOffRead = null;
    if (!mounted) return;
    if (retryLogin || retryLifecycle || localOffRead?.call() == true) {
      // Authenticate from scratch; never reuse the invalidated lease. Give a
      // fresh admission priority, then drain the exact-scope recheck when it
      // finishes (or immediately if admission is no longer eligible).
      unawaited(_admitWorkspace());
      if (_admissionQueue.busy) return;
    }
    final retry = _queuedEnrollmentBinding;
    _queuedEnrollmentBinding = null;
    if (retry != null) unawaited(_recheckExactEnrollmentBinding(retry));
  }

  Future<void> _recheckExactEnrollmentBinding(
    _EnrollmentBindingAttempt attempt,
  ) async {
    bool current() => _canRecheckEnrollmentBinding(attempt);
    if (!current() || !_admissionQueue.tryBegin()) return;
    final foreground = _foregroundLease(), lock = localLock.lockGeneration;
    bool leaseChanged() => !foreground() || localLock.lockGeneration != lock;
    try {
      final id = await _readAuthenticatedWorkspaceSession(
        attempt.scope.owner,
        current,
      );
      if (id == null || !current()) return;
      await workspace.admission.bindSession(attempt.scope, id);
      if (current()) {
        await _readBoundOfflineAuthority(
          attempt.scope,
          stillCurrent: current,
          afterBinding: true,
        );
      }
    } catch (_) {
      // One best-effort refresh of an exact binding; never fall through to
      // admit, recover, roll over, or read a different workspace.
    } finally {
      _finishWorkspaceAdmission(retryInvalidatedLifecycle: leaseChanged());
    }
  }

  void _offlineEnrollmentChanged() {
    if (!offlineEnrollment.confirmed ||
        !offlineEnrollment.enabled ||
        offlineEnrollment.eraseUnknown) {
      _clearOfflineSetting();
      _enrollmentBindingAttempt = _queuedEnrollmentBinding = null;
    }
    final scope = workspace.scope, session = controller.session;
    if (scope != null && session != null) {
      final attempt = (
        identity: controller.identityEpoch,
        lock: localLock.lockGeneration,
        session: session,
        scope: scope,
      );
      final prior = _enrollmentBindingAttempt;
      if ((prior == null ||
              prior.identity != attempt.identity ||
              !prior.scope.same(scope)) &&
          _canRecheckEnrollmentBinding(attempt)) {
        _enrollmentBindingAttempt = attempt;
        // Enrollment may finish while the original authenticated admission is
        // still in flight. Re-evaluate through the normal owner/session read,
        // never by treating enrollment itself as authority to bind.
        if (_admissionQueue.busy) {
          _queuedEnrollmentBinding = attempt;
        } else {
          unawaited(_recheckExactEnrollmentBinding(attempt));
        }
      }
    }
    if (offlineEnrollment.confirmed) {
      if (!offlineEnrollment.busy &&
          (workspace.uploadOnly || workspace.scope == null)) {
        debugPrint(
          'otpanda: offline confirmed, admitting the workspace first '
          '(uploadOnly=${workspace.uploadOnly}, '
          'scope=${workspace.scope == null ? 'none' : 'held'})',
        );
        unawaited(_admitWorkspace());
      } else {
        debugPrint(
          'otpanda: offline confirmed, pulling codes '
          '(enrollmentBusy=${offlineEnrollment.busy}, '
          'uploadOnly=${workspace.uploadOnly}, '
          'scope=${workspace.scope == null ? 'none' : 'held'})',
        );
        unawaited(_pullOfflineCodes());
      }
    }
  }

  bool _manualEnableBound(String owner, int nextEpoch) {
    final scope = workspace.scope;
    return mounted &&
        !_signingOut &&
        workspace.uploadOnly &&
        scope != null &&
        scope.owner == owner &&
        scope.epoch + 1 == nextEpoch &&
        controller.phase == NativeSessionPhase.signedIn &&
        _onlineOwner == owner &&
        localLock.ready &&
        !localLock.locked &&
        localLock.foreground &&
        offlineRuntime.snapshot?.ownerId == owner;
  }

  ({String owner, int identity})? _eligibleLogoutSuccessor;

  Future<Future<bool> Function()?> _prepareLogoutSuccessor(
    String owner,
    int epoch, {
    required bool automatic,
  }) async {
    final identity = controller.identityEpoch,
        device = controller.session?.deviceId;
    Future<bool> current() async =>
        device != null &&
        controller.session?.deviceId == device &&
        controller.identityEpoch == identity &&
        !_signingOut &&
        !controller.protectedLogoutBlocking &&
        await _enrollmentCurrent(owner);
    Future<String?> verifiedSession() async {
      if (!await current()) return null;
      final reply = await bridge.read('/v1/manage/session?view=cache-v1');
      if (reply.status != 200 || !await current()) return null;
      final decoded = jsonDecode(reply.body);
      return decoded is Map &&
              decoded['ownerId'] == owner &&
              decoded['sessionId'] is String
          ? decoded['sessionId'] as String
          : null;
    }

    final id = await verifiedSession();
    if (automatic && controller.session?.hasFreshSeedGrant != true) return null;
    Future<bool> check(String session, {required bool stage}) => automatic
        ? _protectedCleanup.grantedSuccessor(
            owner: owner,
            serverSession: session,
            stage: stage,
          )
        : _protectedCleanup.explicitSuccessor(
            owner: owner,
            serverSession: session,
            stage: stage,
          );
    if (id == null || !await check(id, stage: false) || !await current()) {
      return null;
    }
    return () async {
      if (automatic && widget.holdFixtureGrantedSuccessorStage) return false;
      if (id != await verifiedSession() ||
          (await offlineEnrollment.custody.readOwnerState(owner)).epoch !=
              epoch ||
          !await current()) {
        return false;
      }
      if (!await check(id, stage: true) || !await current()) {
        return false;
      }
      return workspaceSync.resumeForExplicitLogoutSuccessor();
    };
  }

  // A new process no longer has the sign-in grant. Only native checked
  // confirmation for this exact current registration can resume admission.
  Future<bool> _resumeConfirmedGrantLogoutSuccessor(
    String owner,
    bool Function() current,
  ) async {
    if (!_protectedLogoutActive ||
        widget.holdFixtureGrantedSuccessorStage ||
        workspace.scope != null) {
      return false;
    }
    if (!current()) return false;
    final id = await _readAuthenticatedWorkspaceSession(owner, current);
    return id != null &&
        current() &&
        await _protectedCleanup.grantedSuccessor(
          owner: owner,
          serverSession: id,
          stage: true,
        ) &&
        current() &&
        workspaceSync.resumeForExplicitLogoutSuccessor();
  }

  void _localOfflineDisabled(String owner) {
    unawaited(_reportOfflineDisabled(owner));
    if (!_admissionQueue.busy) {
      unawaited(_admitWorkspace());
      return;
    }
    // A verified local OFF can overtake an older authenticated admission.
    // Do not lose its one new read if that older request fails or took its
    // snapshot before the erase. This event grants no authority: the fresh
    // attempt still has to obtain its own exact native retirement proof.
    final session = NativeAdmissionSessionFence(controller);
    final lock = localLock.lockGeneration, boundary = _admissionSessionBoundary;
    final foreground = _foregroundLease();
    _queuedLocalOffRead = () =>
        foreground() &&
        !_signingOut &&
        session.current &&
        boundary == _admissionSessionBoundary &&
        lock == localLock.lockGeneration &&
        localLock.ready &&
        !localLock.locked &&
        localLock.foreground &&
        _onlineOwner == owner &&
        offlineEnrollment.owner == owner &&
        !offlineEnrollment.enabled &&
        !(workspace.uploadOnly &&
            workspace.scope?.owner == owner &&
            offlineRuntime.snapshot?.ownerId == owner);
  }

  Future<void> _reportOfflineDisabled(String owner) async {
    final identity = controller.identityEpoch, lock = localLock.lockGeneration;
    final foreground = _foregroundLease();
    bool current() =>
        foreground() &&
        !_signingOut &&
        _onlineOwner == owner &&
        controller.phase == NativeSessionPhase.signedIn &&
        controller.identityEpoch == identity &&
        localLock.lockGeneration == lock &&
        localLock.ready &&
        !localLock.locked &&
        localLock.foreground;
    await offlineDisableReporter.drain(owner, current);
  }

  String? _admittedOnlineOwner;
  String? get _onlineOwner => _admittedOnlineOwner;
  set _onlineOwner(String? next) {
    if (_admittedOnlineOwner == next) return;
    _admittedOnlineOwner = next;
    _publishOfflineAffordance();
  }

  Future<bool> _currentOfflineOwner(String owner) async =>
      mounted &&
      _onlineOwner == owner &&
      controller.phase == NativeSessionPhase.signedIn &&
      localLock.ready &&
      !localLock.locked &&
      localLock.foreground;

  /// Current-check for the offline enrollment flow. The passkey sheet hands
  /// its result back before Flutter reports `resumed` (the same ordering
  /// exportCurrent handles), and the lock controller marks foreground=false on
  /// any non-resumed state, so a check made right at the callback would fail
  /// and cancel the enrollment. Wait, bounded, for the settle, then run the
  /// same checks; a user who really left still fails them.
  Future<bool> _enrollmentCurrent(String owner) async =>
      await _foreground.settled() && await _currentOfflineOwner(owner);

  /// Positive key loss anywhere (offline reads, the status loop): the copies
  /// can never be read again, so they are deleted now (settled #526). Local
  /// only; offline allowed; no questions asked.
  void eraseUnreadableOfflineCopies(String owner) {
    unawaited(offlineEnrollment.eraseUnreadable(owner));
  }

  void _automaticRetirementObserved(String owner, int through) {
    final lastSetting = _lastOfflineSetting?.scope;
    if (lastSetting != null &&
        lastSetting.owner == owner &&
        lastSetting.epoch <= through) {
      _clearOfflineSetting();
    }
    final bound = _boundOffScope;
    if (bound != null && bound.owner == owner && bound.epoch <= through) {
      _boundOffScope = null;
    }
    final pending = _pendingOffCheck?.scope;
    if (pending != null && pending.owner == owner && pending.epoch <= through) {
      _pendingOffCheck = null;
    }
    offlineRuntime.retireLocalCodesThrough(owner, through);
    unawaited(_admitWorkspace());
  }

  void _observeNativeWorkspaceAfterStatus() {
    final scope = workspace.scope;
    if (scope == null || workspace.uploadOnly) return;
    unawaited(() async {
      if (!await workspace.verifyMountedAuthority(
            scope,
            permitRetiredUpload: false,
          ) &&
          identical(workspace.scope, scope)) {
        unawaited(_admitWorkspace());
      }
    }());
  }

  // Root lifetime, not Settings route lifetime. The tuple includes the full
  // admitted native scope and the app identity/unlock lifetime.
  _OfflineSettingScope? get _offlineSettingScope {
    final scope = workspace.scope;
    return scope == null
        ? null
        : (
            identity: controller.identityEpoch,
            lock: localLock.lockGeneration,
            owner: scope.owner,
            install: scope.install,
            epoch: scope.epoch,
            namespace: scope.namespace,
            path: scope.path,
          );
  }

  // Catalog arrival refreshes the runtime even when the mounted workspace
  // itself has not changed. Settings must re-read its exact readiness proof.
  late final Listenable _offlineSettingChanges = Listenable.merge([
    workspace,
    offlineRuntime,
  ]);
  ({_OfflineSettingScope scope, bool ready})? _lastOfflineSetting;
  int _offlineSettingRead = 0;

  void _clearOfflineSetting() {
    _offlineSettingRead++;
    _lastOfflineSetting = null;
  }

  Future<bool?> _readOfflineSetting(String owner) async {
    final scope = _offlineSettingScope;
    bool applicable() =>
        mounted &&
        !_signingOut &&
        workspace.hasLocalView &&
        _offlineSettingScope == scope &&
        offlineEnrollment.owner == owner &&
        offlineEnrollment.confirmed &&
        offlineEnrollment.enabled &&
        !offlineEnrollment.eraseUnknown;
    if (scope == null || scope.owner != owner || !applicable()) return null;
    final read = ++_offlineSettingRead;
    final ready = await workspace.offlineReadiness(owner);
    if (read != _offlineSettingRead || !applicable()) return null;
    if (ready != null) _lastOfflineSetting = (scope: scope, ready: ready);
    final last = _lastOfflineSetting;
    return last?.scope == scope ? last?.ready : null;
  }

  // Root-owned fields are not necessarily accompanied by a workspace or
  // enrollment event. Publish their transitions without moving ownership.
  final _offlineAffordanceRevision = ValueNotifier(0);
  bool _offlineAffordanceClosed = false;
  void _publishOfflineAffordance() {
    // A previously started sign-out may settle after root disposal.
    if (!_offlineAffordanceClosed) _offlineAffordanceRevision.value++;
  }

  NativeWorkspaceScope? _storedBoundOffScope;
  NativeWorkspaceScope? get _boundOffScope => _storedBoundOffScope;
  set _boundOffScope(NativeWorkspaceScope? next) {
    if (identical(_storedBoundOffScope, next)) return;
    _storedBoundOffScope = next;
    _publishOfflineAffordance();
  }

  ({NativeWorkspaceScope scope, Object ticket})? _pendingOffCheck;
  bool _rootSigningOut = false;
  bool get _signingOut => _rootSigningOut;
  set _signingOut(bool next) {
    if (_rootSigningOut == next) return;
    _rootSigningOut = next;
    _publishOfflineAffordance();
  }

  bool _offScopeCurrent(NativeWorkspaceScope s) {
    final saved = offlineRuntime.snapshot;
    return mounted &&
        !_signingOut &&
        !workspace.uploadOnly &&
        (controller.phase == NativeSessionPhase.signedIn ||
            controller.phase == NativeSessionPhase.offline) &&
        localLock.ready &&
        !localLock.locked &&
        localLock.foreground &&
        identical(workspace.scope, s) &&
        saved != null &&
        saved.ownerId == s.owner &&
        saved.installId == s.install &&
        saved.epoch == s.epoch;
  }

  bool _hasLocalOfflineAuthority(String owner) {
    final s = _boundOffScope;
    return s != null && s.owner == owner && _offScopeCurrent(s);
  }

  Future<void> _readBoundOfflineAuthority(
    NativeWorkspaceScope scope, {
    bool Function()? stillCurrent,
    bool afterBinding = false,
  }) async {
    if (stillCurrent?.call() == false ||
        _signingOut ||
        !offlineRuntime.canPresentOrEdit ||
        !_offScopeCurrent(scope) ||
        (!afterBinding && identical(_pendingOffCheck?.scope, scope)) ||
        identical(_boundOffScope, scope)) {
      return;
    }
    final foreground = _foregroundLease();
    final identity = controller.identityEpoch, lock = localLock.lockGeneration;
    // A completed exact bind may overtake a check made against the old
    // unbound journal. Check native authority again, and ignore the old reply.
    final ticket = Object();
    _pendingOffCheck = (scope: scope, ticket: ticket);
    try {
      await workspace.admission.requireBoundSession(scope);
      if (stillCurrent?.call() == false ||
          !foreground() ||
          !offlineRuntime.canPresentOrEdit ||
          !_offScopeCurrent(scope) ||
          controller.identityEpoch != identity ||
          localLock.lockGeneration != lock ||
          !identical(_pendingOffCheck?.ticket, ticket)) {
        return;
      }
      _boundOffScope = scope;
      offlineEnrollment.bindOwner(scope.owner);
      if (mounted) setState(() {});
      await offlineEnrollment.refresh();
    } catch (_) {
      // Legacy, corrupt, inaccessible or mismatched binding is display-only.
    } finally {
      if (identical(_pendingOffCheck?.ticket, ticket)) _pendingOffCheck = null;
    }
  }

  Future<LocalOfflineDisable?> _captureOfflineDisable() async {
    final scope = _boundOffScope;
    if (scope == null) return null;
    final owner = scope.owner;
    final foreground = _foregroundLease();
    final identity = controller.identityEpoch, lock = localLock.lockGeneration;
    bool current() =>
        foreground() &&
        _hasLocalOfflineAuthority(owner) &&
        identical(_boundOffScope, scope) &&
        offlineEnrollment.owner == owner &&
        controller.identityEpoch == identity &&
        localLock.lockGeneration == lock;
    try {
      if (!current()) return null;
      await workspace.admission.requireBoundSession(scope);
      if (!current()) return null;
      final journal = await offlineEnrollment.sync.enrollmentJournal(owner);
      if (!current() ||
          journal == null ||
          journal.installId != scope.install ||
          journal.phase != SeedEnrollmentPhase.confirmed) {
        return null;
      }
      Future<bool> validate() async {
        try {
          await workspace.admission.requireBoundSession(scope);
          if (!current()) return false;
          final actual = await offlineEnrollment.sync.enrollmentJournal(owner);
          return current() &&
              actual?.phase == SeedEnrollmentPhase.confirmed &&
              actual?.installId == scope.install &&
              actual?.keyId == journal.keyId;
        } catch (_) {
          return false;
        }
      }

      return (
        owner: owner,
        install: scope.install,
        epoch: scope.epoch,
        keyId: journal.keyId,
        current: current,
        validate: validate,
      );
    } catch (_) {
      return null;
    }
  }

  void _workspaceChanged() {
    if (!mounted) return;
    if (!workspace.hasLocalView ||
        (_lastOfflineSetting != null &&
            _lastOfflineSetting!.scope != _offlineSettingScope)) {
      _clearOfflineSetting();
    }
    final scope = workspace.scope;
    if (!identical(_boundOffScope, scope)) _boundOffScope = null;
    if (scope != null) unawaited(_readBoundOfflineAuthority(scope));
    setState(() {});
  }

  int _admissionSessionBoundary = 0;

  ({
    NativeSession candidate,
    bool Function() eligible,
    LocalDisplayResult result,
  })?
  _preparedColdDisplay;

  Future<VoidCallback?> _prepareColdRenewalDisplay(
    NativeSession candidate,
    bool Function() pending,
  ) async {
    final scope = workspace.scope;
    if (scope == null) return null;
    final lock = localLock.lockGeneration;
    final foreground = _foregroundLease();
    bool eligible() =>
        mounted &&
        foreground() &&
        !_signingOut &&
        !controller.protectedLogoutBlocking &&
        navigationHistory.route == 'codes' &&
        localLock.foreground &&
        localLock.mayPresent &&
        localLock.lockGeneration == lock &&
        identical(workspace.scope, scope) &&
        workspace.hasLocalView;
    bool current() => eligible() && workspace.showsColdHydration && pending();
    if (!current()) return null;
    await workspace.admission.requireRenewalBinding(scope, candidate.deviceId);
    if (!current()) return null;
    final custody = AndroidSeedCustody();
    final result = await workspace.readColdRenewalDisplay(
      scope,
      pending: current,
      source: (
        readCatalog: () => custody.readColdRenewalCatalog(
          ownerId: scope.owner,
          installId: scope.install,
          epoch: scope.epoch,
          namespace: scope.namespace,
          renewedDevice: candidate.deviceId,
        ),
        generate: (entry, version, seconds) =>
            custody.generateColdRenewalDisplay(
              ownerId: scope.owner,
              installId: scope.install,
              epoch: scope.epoch,
              namespace: scope.namespace,
              renewedDevice: candidate.deviceId,
              entryId: entry,
              seedVersion: version,
              unixSeconds: seconds,
            ),
      ),
    );
    if (!current() || result == null || !result.current()) return null;
    await workspace.admission.requireRenewalBinding(scope, candidate.deviceId);
    if (!current() || !result.current()) return null;
    return () {
      if (eligible() && result.current()) {
        final firstFrame = (
          candidate: candidate,
          eligible: eligible,
          result: result,
        );
        _preparedColdDisplay = firstFrame;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (identical(
            _preparedColdDisplay?.result.current,
            firstFrame.result.current,
          )) {
            _preparedColdDisplay = null;
          }
        });
      }
    };
  }

  LocalDisplayResult? _takeColdRenewalDisplay(
    String owner,
    NativeSession? session,
    int epoch,
    bool Function() present,
  ) {
    final staged = _preparedColdDisplay;
    if (staged == null) return null;
    _preparedColdDisplay = null;
    final scope = workspace.scope;
    if (session == null ||
        !identical(session, staged.candidate) ||
        !identical(controller.session, session) ||
        controller.identityEpoch != epoch ||
        scope?.owner != owner ||
        !staged.eligible() ||
        !present() ||
        !staged.result.current()) {
      return null;
    }
    bool sameRegistration() =>
        present() &&
        staged.result.present() &&
        controller.identityEpoch == epoch &&
        controller.session?.deviceId == session.deviceId &&
        (controller.phase == NativeSessionPhase.signedIn ||
            controller.phase == NativeSessionPhase.offline);
    return (
      codes: staged.result.codes,
      invalidated: staged.result.invalidated,
      current: () =>
          sameRegistration() && localLock.foreground && staged.result.current(),
      present: sameRegistration,
    );
  }

  Future<void> _admitWorkspace({bool retryIfBusy = false}) async {
    if (!mounted ||
        !_importForeground ||
        _signingOut ||
        _nativeSignOutBootPending ||
        NativeSessionController.isolateSignOutPending ||
        (_protectedLogoutActive &&
            (!_protectedBootSettled || controller.protectedLogoutBlocking)) ||
        controller.phase != NativeSessionPhase.signedIn ||
        !localLock.ready ||
        localLock.locked ||
        !localLock.foreground ||
        !_admissionQueue.tryBegin(retryIfBusy: retryIfBusy)) {
      return;
    }
    final fence = NativeAdmissionSessionFence(controller);
    final identity = controller.identityEpoch,
        boundary = _admissionSessionBoundary,
        lock = localLock.lockGeneration;
    final foreground = _foregroundLease();
    bool current() =>
        mounted &&
        !_signingOut &&
        !controller.protectedLogoutBlocking &&
        fence.current &&
        _admissionSessionBoundary == boundary &&
        foreground() &&
        localLock.ready &&
        !localLock.locked &&
        localLock.foreground &&
        localLock.lockGeneration == lock;
    try {
      if (!current()) return;
      final r = await bridge.read('/v1/manage/session');
      if (r.status != 200 || !current()) return;
      final j = jsonDecode(r.body), owner = j is Map ? j['ownerId'] : null;
      if (owner is String && owner.isNotEmpty) {
        await SeedInstallId(
          SeedInstallIdChannelStore(
            const MethodChannel('app.otpanda/seed-custody'),
          ),
        ).get();
        if (!current()) return;
        _onlineOwner = owner;
        bool authenticated() => current() && _onlineOwner == owner;
        unawaited(_reportOfflineDisabled(owner));
        offlineEnrollment.bindOwner(owner);
        await offlineEnrollment.refresh();
        if (!authenticated()) return;

        // Spend only the grant for this exact admission attempt. Renewal may
        // rebox the session but may not substitute a different grant.
        final held = controller.session;
        final seed = held?.seedGrant, secret = held?.seedSecret;
        bool sameGrant() =>
            authenticated() &&
            seed != null &&
            secret != null &&
            controller.session?.seedGrant == seed &&
            controller.session?.seedSecret == secret;
        void consumeHeldGrant() {
          if (sameGrant()) controller.consumeSeedGrant();
        }

        await runNativeAdmissionHandoff(
          current: authenticated,
          resume: () async =>
              offlineEnrollment.confirmed &&
              await _resumeConfirmedGrantLogoutSuccessor(owner, authenticated),
          continueAdmission: (resumed) async {
            if (resumed) {
              consumeHeldGrant();
            } else if (held != null &&
                seed != null &&
                secret != null &&
                sameGrant()) {
              if (offlineEnrollment.confirmed) {
                // Already enrolled: link only this sign-in to the enrolled key.
                final linked = await offlineEnrollment.linkSession(
                  grant: SeedEnrollGrant(seed, secret),
                );
                if (linked || !held.hasFreshSeedGrant) consumeHeldGrant();
              } else if (!held.hasFreshSeedGrant) {
                debugPrint(
                  'otpanda: offline sign-in grant went stale unspent; settings setup remains',
                );
                consumeHeldGrant();
              } else {
                await offlineEnrollment.setUp(
                  grant: SeedEnrollGrant(seed, secret),
                );
                if (!authenticated()) return;
                if (offlineEnrollment.confirmed) {
                  consumeHeldGrant();
                } else {
                  debugPrint(
                    'otpanda: offline auto-enrollment did not confirm: ${offlineEnrollment.message ?? 'no detail'}',
                  );
                }
              }
            }
            if (!authenticated()) return;
            await workspace.admitAuthenticated(
              owner,
              authenticated: authenticated,
            );
          },
        );
        if (!authenticated()) return;
        final scope = workspace.scope;
        if (authenticated() &&
            (scope == null ||
                _boundOffScope != scope ||
                !offlineRuntime.canPresentOrEdit ||
                !offlineEnrollment.enabled)) {
          try {
            final id = await _readAuthenticatedWorkspaceSession(
              owner,
              authenticated,
            );
            if (id != null && authenticated()) {
              if (_protectedLogoutActive && scope == null) {
                final eligible = await _protectedCleanup
                    .canStartExplicitSuccessor(owner, id);
                if (!authenticated()) return;
                final next = eligible
                    ? (owner: owner, identity: identity)
                    : null;
                if (next != _eligibleLogoutSuccessor) {
                  setState(() => _eligibleLogoutSuccessor = next);
                  _publishOfflineAffordance();
                }
              }
              if (scope != null &&
                  scope.owner == owner &&
                  _offScopeCurrent(scope) &&
                  offlineRuntime.canPresentOrEdit &&
                  offlineEnrollment.enabled) {
                await workspace.admission.bindSession(scope, id);
                if (!authenticated()) return;
                await _readBoundOfflineAuthority(
                  scope,
                  stillCurrent: authenticated,
                  afterBinding: true,
                );
              } else {
                // A live exact registration and a cause-specific native
                // retirement record are required even for upload-only access.
                final automatic = await workspace.admission.automaticRecovery(
                  owner,
                  id,
                );
                if (!authenticated()) return;
                final rolled =
                    offlineEnrollment.confirmed &&
                    (automatic != null
                        ? await workspace.automaticRolloverAuthenticated(
                            owner,
                            id,
                            authenticated,
                          )
                        : await workspace.rolloverAuthenticated(
                            owner,
                            id,
                            authenticated,
                          ));
                if (!authenticated()) return;
                if (rolled) {
                  final fresh = workspace.scope;
                  if (fresh != null) {
                    await _readBoundOfflineAuthority(
                      fresh,
                      stillCurrent: authenticated,
                    );
                  }
                } else if (automatic != null) {
                  // Automatic cleanup never destroys the queue or uses the
                  // old workspace for display or generation. Reconnect drains it.
                  await workspace.openAutomaticRetiredForUpload(
                    owner,
                    id,
                    authenticated,
                  );
                } else {
                  final settled = await workspace.openRetiredForUpload(
                    owner,
                    id,
                    authenticated,
                  );
                  if (authenticated() && settled?.discard == true) {
                    offlineEnrollment.retiredDiscardSettled(
                      owner,
                      settled!.scope.epoch,
                    );
                  }
                }
              }
            }
          } catch (_) {
            // Do not infer a new scope or delete an unreadable old queue.
          }
        }
        if (authenticated() &&
            workspace.scope?.owner == owner &&
            offlineRuntime.snapshot?.ownerId == owner) {
          workspaceSync.connectionRestored();
        }
        if (authenticated()) unawaited(_pullOfflineCodes());
      }
    } catch (_) {
    } finally {
      _finishWorkspaceAdmission(
        retryInvalidatedLifecycle:
            !foreground() || localLock.lockGeneration != lock,
        // The replacement login's listener could not enter while this stale
        // admission was busy. Give the new login a fresh attempt.
        retryLogin:
            mounted &&
            controller.phase == NativeSessionPhase.signedIn &&
            (controller.identityEpoch != identity ||
                _admissionSessionBoundary != boundary),
      );
    }
  }

  bool get _usesProtectedLogoutFixture => _logoutQualificationEnabled();

  /// The protected sign-out path is the real Android path. Other platforms keep
  /// the ordinary flow until their own native storage boundary exists.
  bool get _protectedLogoutActive => Platform.isAndroid;

  bool _protectedBootSettled = false;
  bool _protectedLogoutRunning = false;
  ({
    LogoutWorkspace old,
    NativeWorkspaceScope target,
    int generation,
    bool Function() sameSession,
  })?
  _protectedLogoutWriter;
  LogoutWorkspace? _protectedClosedWriter;
  late final NativeLogoutRecovery _protectedLogout;
  late final AndroidLogoutRecoveryCleanup _protectedCleanup;
  static const _logoutCell = AndroidProtectedLogoutJournalCell();

  void _configureProtectedLogout() {
    _protectedCleanup = AndroidLogoutRecoveryCleanup(
      closeOldWriter: (old) async {
        if (widget.holdFixtureWriterClose) return false;
        if (_protectedClosedWriter == old) return true;
        final writer = _protectedLogoutWriter;
        if (writer == null) {
          // This verifies the exact native deny and that the process has not
          // yet opened workspace access. It is not a live session proof.
          if (_protectedBootSettled ||
              workspace.scope != null ||
              !await _protectedCleanup.coldWriterAbsent(old)) {
            return false;
          }
          _protectedClosedWriter = old;
          return true;
        }
        if (writer.old != old) return false;
        final done = await workspace.closeConfirmedLogoutWriter(
          (target: writer.target, generation: writer.generation),
          verifyProtectedDenial: () async => _protectedLogoutWriter?.old == old,
          originalSessionCurrent: writer.sameSession,
          drainExactWriters: () =>
              workspaceSync.suspendAndDrainForConfirmedLogout(
                timeout: const Duration(seconds: 8),
              ),
        );
        if (done) _protectedClosedWriter = old;
        return done;
      },
    );
    _protectedLogout = NativeLogoutRecovery(
      journal: const ProtectedNativeLogoutJournal(_logoutCell),
      cleanup: _protectedCleanup,
    );
  }

  /// False is a live, unresolved operation, not a corrupt or missing journal.
  Future<bool> _resumeProtectedLogout() async {
    if (!_protectedLogoutActive) return true;
    if (_protectedLogoutRunning) return false;
    _protectedLogoutRunning = true;
    try {
      final result = await _protectedLogout.resume();
      if (result == NativeLogoutRecoveryResult.busy) return false;
      // Journal settlement never calls a live sign-out/presentation method.
      // PREPARED proves no revocation or local denial and does not block an
      // otherwise valid startup. The retained entry still bars a new protected
      // sign-out attempt. Confirmed-but-unsettled or unreadable state keeps the
      // existing protected boot hold; neither supplies live session authority.
      if (!_protectedBootSettled && mounted) {
        final unresolved = switch (result) {
          NativeLogoutRecoveryResult.complete ||
          NativeLogoutRecoveryResult.noWork ||
          NativeLogoutRecoveryResult.preparedUnresolved => false,
          _ => true,
        };
        if (unresolved) {
          controller.reportProtectedJournalUnreadable(true);
        } else {
          try {
            controller.reportProtectedJournalUnreadable(
              !await _protectedCleanup.beginWorkspaceAccess(),
            );
          } catch (_) {
            controller.reportProtectedJournalUnreadable(true);
          }
        }
      }
      if (!controller.protectedLogoutBlocking) _protectedBootSettled = true;
      return true;
    } finally {
      _protectedLogoutRunning = false;
    }
  }

  late final SeedStatusChannel _statusNative;
  bool _checkingNativeBoot = false;
  bool _nativeSignOutBootPending = false;
  bool _nativeSignOutStatusUnknown = false;
  Future<bool> Function()? _requestNativeSignOutStop;

  Future<void> _finishNativeBoot() async {
    if (!mounted || _checkingNativeBoot) return;
    _checkingNativeBoot = true;
    var ready = false;
    var statusUnknown = false;
    try {
      final oldReservation = NativeSessionController.disposedSignOutReservation;
      final nativePending = await const AndroidKeystoreAdapter()
          .nativeSignOutPending()
          .timeout(const Duration(seconds: 3));
      if (!nativePending) {
        NativeSessionController.acceptDisposedNativeSettlement(oldReservation);
      }
      if (!nativePending &&
          !NativeSessionController.isolateSignOutPending &&
          mounted) {
        // A hung ticketless cold step must not leave the startup view blank.
        // The same-isolate owner survives this view timeout and returns busy
        // to another caller until the original operation actually returns.
        ready = await _resumeProtectedLogout().timeout(
          const Duration(seconds: 8),
          onTimeout: () {
            statusUnknown = true;
            return false;
          },
        );
      }
    } catch (_) {
      // No pending-state readback means we cannot start a replacement.
      statusUnknown = true;
    } finally {
      _checkingNativeBoot = false;
      if (mounted) {
        _nativeSignOutBootPending = !ready;
        _nativeSignOutStatusUnknown = statusUnknown;
        if (ready) {
          if (!_protectedLogoutActive || !controller.protectedLogoutBlocking) {
            // An already-recorded native erase does not need an online session,
            // but it must not start ahead of the process sign-out readiness check.
            unawaited(_statusNative.retryPending().catchError((Object _) {}));
            if (_protectedLogoutActive) _lockChanged();
          }
          _rootPresentation.read(_androidBootReady.notifier).reveal();
        }
        setState(() {});
      }
    }
  }

  Future<SettingsDeviceSignOutTarget?> _captureSettingsDeviceSignOut() async {
    final session = controller.session;
    final scope = workspace.scope;
    final owner = _onlineOwner;
    final generation = controller.signOutSessionGeneration;
    final lock = localLock.lockGeneration;
    final auth = controller.auth;
    final android = AndroidKeystoreAdapter();
    if (session == null ||
        (scope != null && scope.owner != owner) ||
        !auth.canCaptureSignOutRegistration ||
        NativeSessionController.isolateSignOutPending ||
        _signingOut) {
      return null;
    }
    bool sameSession() =>
        mounted &&
        generation == controller.signOutSessionGeneration &&
        identical(session, controller.session);
    bool sameScope() =>
        sameSession() &&
        owner == _onlineOwner &&
        identical(scope, workspace.scope) &&
        lock == localLock.lockGeneration;
    bool current() =>
        sameScope() &&
        !_signingOut &&
        !NativeSessionController.isolateSignOutPending &&
        auth.canCaptureSignOutRegistration;
    if (!current()) return null;
    final ticket = await android.captureSignOutRegistration(session.deviceId);
    if (ticket == null ||
        !current() ||
        !await android.isSignOutRegistrationCurrent(ticket) ||
        !current()) {
      return null;
    }
    // The ordinary capture reserves an admission binding that only the ordinary
    // sign-out retires. Take it for exactly the installs that ordinary path
    // handles, or the protected journal would leave a selection nothing ever
    // releases.
    if (!usesProtectedSettingsSignOut(
          protectedLogoutActive: _protectedLogoutActive,
          hasWorkspaceScope: scope != null,
        ) &&
        (!await workspace.admission.captureOrdinarySignOutSelection(
              ticket,
              owner,
              scope,
            ) ||
            !current())) {
      return null;
    }
    final count = scope == null
        ? null
        : offlineRuntime.pendingChangeCountForScope(
            scope.owner,
            scope.install,
            scope.epoch,
          );
    bool used = false;
    int? retiredPresentation;
    bool mayPresent() =>
        (sameSession() && identical(scope, workspace.scope)) ||
        (mounted &&
            retiredPresentation != null &&
            controller.signOutSessionGeneration == retiredPresentation &&
            controller.session == null);
    Future<bool> stillLive() async =>
        current() &&
        await android.isSignOutRegistrationCurrent(ticket) &&
        current();
    Object? finalization;
    Timer? noticeTimer;
    var nativeRefused = false;
    final pendingNotice = Completer<ScopedSignOutResult>();
    Future<bool> beginNativeFinalization() async {
      if (!current()) return false;
      finalization = controller.beginExactSignOutFinalization(
        generation,
        session,
      );
      if (finalization == null) return false;
      _admissionSessionBoundary++;
      bool nativeStopRequested = false;
      _requestNativeSignOutStop = () async {
        if (nativeStopRequested) return false;
        nativeStopRequested = true;
        try {
          final stopped = await android.finishExactNativeSignOut(ticket);
          final held = finalization;
          if (stopped && held != null) {
            controller.endExactSignOutFinalization(held);
          }
          return stopped;
        } catch (_) {
          return false;
        } finally {
          nativeStopRequested = false;
        }
      };
      // This only returns a status to Settings. It must not cancel work or
      // release either lease, even if the native call never replies.
      noticeTimer = Timer(const Duration(seconds: 12), () {
        pendingNotice.complete(
          ScopedSignOutResult.confirmedRetirementInProgress,
        );
      });
      try {
        nativeRefused = !await android.beginExactNativeSignOut(ticket);
        return !nativeRefused && sameScope();
      } catch (_) {
        return false;
      }
    }

    Future<ScopedSignOutResult> retireExact() async {
      if (used) return ScopedSignOutResult.unconfirmed;
      used = true;
      try {
        if (!await stillLive()) return ScopedSignOutResult.unconfirmed;
        final result =
            usesProtectedSettingsSignOut(
              protectedLogoutActive: _protectedLogoutActive,
              hasWorkspaceScope: scope != null,
            )
            ? await _protectedSettingsSignOut(
                scope,
                session.deviceId,
                ticket,
                current,
                sameSession,
                stillLive,
                beginNativeFinalization,
              )
            : await _ordinarySettingsSignOut(
                scope,
                session.deviceId,
                ticket,
                current,
                sameSession,
                sameScope,
                stillLive,
                beginNativeFinalization,
              );
        if (result != ScopedSignOutResult.complete) return result;
        if (finalization == null ||
            !sameSession() ||
            (!identical(scope, workspace.scope) &&
                !(_protectedLogoutActive &&
                    workspace.scope == null &&
                    _protectedClosedWriter != null))) {
          return ScopedSignOutResult.confirmedWithoutLocalRetirement;
        }
        // This is the same original reserved Dart session, not a newly
        // presented session which happens to reuse the device ID.
        if (scope != null && identical(scope, workspace.scope)) {
          workspace.lock();
        }
        if (!controller.acceptProtectedLogout(
          session.deviceId,
          cleanupPending: false,
          expectedSessionGeneration: generation,
          finalization: finalization,
        )) {
          return ScopedSignOutResult.confirmedWithoutLocalRetirement;
        }
        retiredPresentation = controller.signOutSessionGeneration;
        bridge.clearConfirmedSignOutPresentation();
        return result;
      } finally {
        final held = finalization;
        var terminal = nativeRefused;
        if (held != null && !terminal) {
          terminal = await _requestNativeSignOutStop?.call() == true;
        }
        _requestNativeSignOutStop = null;
        noticeTimer?.cancel();
        if (held != null && terminal) {
          controller.endExactSignOutFinalization(held);
          if (mounted &&
              !sameSession() &&
              controller.phase == NativeSessionPhase.signedIn) {
            unawaited(_admitWorkspace(retryIfBusy: true));
          }
        }
      }
    }

    return (
      pendingCount: count,
      current: current,
      execute: () => Future.any([retireExact(), pendingNotice.future]),
      mayPresentResult: mayPresent,
    );
  }

  Future<ScopedSignOutResult> _ordinarySettingsSignOut(
    NativeWorkspaceScope? scope,
    String device,
    String ticket,
    bool Function() current,
    bool Function() sameSession,
    bool Function() sameScope,
    Future<bool> Function() stillLive,
    Future<bool> Function() beginNativeFinalization,
  ) async {
    final auth = controller.auth;
    final request = await auth.prepareLogoutReplay(device, current: current);
    if (!await stillLive()) return ScopedSignOutResult.unconfirmed;
    final code = await auth.replaySignedLogout(device, request);
    if (code != 204) return ScopedSignOutResult.unconfirmed;
    if (!await stillLive() || !await beginNativeFinalization()) {
      return ScopedSignOutResult.confirmedWithoutLocalRetirement;
    }
    _signingOut = true;
    try {
      if (await workspace.settleOrdinarySignOut(
            scope,
            currentSession: () =>
                sameScope() && auth.canCaptureSignOutRegistration,
            settleExact: () =>
                AndroidKeystoreAdapter().retireSignOutRegistration(ticket),
          ) &&
          sameSession()) {
        return ScopedSignOutResult.complete;
      }
    } catch (_) {
      // The positive server response is still known even if local readback failed.
    } finally {
      _signingOut = false;
    }
    return ScopedSignOutResult.confirmedWithoutLocalRetirement;
  }

  Future<ScopedSignOutResult> _protectedSettingsSignOut(
    NativeWorkspaceScope? scope,
    String device,
    String ticket,
    bool Function() current,
    bool Function() sameSession,
    Future<bool> Function() stillLive,
    Future<bool> Function() beginNativeFinalization,
  ) async {
    if (_protectedLogoutRunning ||
        scope == null ||
        scope.owner != _onlineOwner) {
      return ScopedSignOutResult.unconfirmed;
    }
    _protectedLogoutRunning = true;
    try {
      // A Settings decision never adopts a prior stored operation/ticket.
      if (await const ProtectedNativeLogoutJournal(_logoutCell).read() !=
              null ||
          !await stillLive()) {
        return ScopedSignOutResult.unconfirmed;
      }
      final prepared = await prepareAndroidLogoutJournalEntry(
        auth: controller.auth,
        cell: _logoutCell,
        scope: scope,
        expectedDevice: device,
        current: current,
        currentFingerprint:
            AndroidKeystoreAdapter().readLogoutCredentialFingerprint,
      );
      if (!await stillLive()) return ScopedSignOutResult.unconfirmed;
      final writer = workspace.captureLogoutWriter(prepared.workspace);
      if (writer == null) return ScopedSignOutResult.unconfirmed;
      _protectedLogoutWriter = (
        old: prepared.workspace,
        target: writer.target,
        generation: writer.generation,
        sameSession: sameSession,
      );
      _protectedClosedWriter = null;
      final live = NativeLogoutRecovery(
        journal: ProtectedNativeLogoutJournal(
          AndroidProtectedLogoutJournalCell.forLivePreparation(ticket),
        ),
        cleanup: _protectedCleanup,
      );
      final outcome = await live.begin(
        prepared,
        dispatchLive: (old, request) async {
          // This runs after journal publication and exact readback. Replacing
          // the registration while publication was held cannot dispatch it.
          if (!await stillLive()) return 0;
          return controller.auth.replaySignedLogout(old.device, request);
        },
        denyLiveStorage: (old) async {
          if (!await stillLive() || !await beginNativeFinalization()) {
            return LogoutCleanupStep.superseded;
          }
          return _protectedCleanup.denyThenEraseWithRegistration(old, ticket);
        },
        finishLiveCredentials: (old) async {
          if (!sameSession()) return LogoutCleanupStep.superseded;
          return _protectedCleanup.finishCredentialsWithRegistration(
            old,
            ticket,
          );
        },
      );
      return switch (outcome) {
        NativeLogoutRecoveryResult.complete when sameSession() =>
          ScopedSignOutResult.complete,
        NativeLogoutRecoveryResult.complete ||
        NativeLogoutRecoveryResult.cleanupPending ||
        NativeLogoutRecoveryResult.superseded =>
          ScopedSignOutResult.confirmedWithoutLocalRetirement,
        _ => ScopedSignOutResult.unconfirmed,
      };
    } finally {
      _protectedLogoutRunning = false;
    }
  }

  Future<void> _signOut() async {
    if (_signingOut || NativeSessionController.isolateSignOutPending) return;
    _signingOut = true;
    _boundOffScope = null;
    _pendingOffCheck = null;
    try {
      _onlineOwner = null;
      offlineEnrollment.bindOwner(null);
      await workspace.invalidate();
      await controller.signOut();
    } catch (_) {
      if (mounted) setState(() {});
    } finally {
      _signingOut = false;
    }
  }

  final passkeys = AndroidPasskeySource();
  late final _rootPresentation = ProviderContainer(
    overrides: [
      offlineSetupSource.overrideWithValue(offlineSetupProgress),
      _androidRouteSource.overrideWithValue((
        changes: Listenable.merge([
          controller,
          localLock.lockGenerationChanges,
          offlineEnrollment,
        ]),
        read: _readWorkspaceChrome,
      )),
    ],
  );
  late final ProviderSubscription<_AndroidWorkspaceChrome> _routeChrome;
  bool _routePaintPending = false;
  void _watchRouteChrome() {
    _routeChrome = _rootPresentation.listen(_androidWorkspaceChrome, (
      prior,
      next,
    ) {
      if (prior == next || _routePaintPending) return;
      _routePaintPending = true;
      // Sources may publish during a sibling frame. This requests only a
      // paint. The existing lock curtain and every command stay live-fenced.
      scheduleMicrotask(() {
        _routePaintPending = false;
        if (mounted) setState(() {});
      });
    });
  }

  late final NativeOfflineSettingAffordanceSource _offlineAffordances = (
    changes: Listenable.merge([
      controller,
      workspace,
      workspace.offlineViewChanges,
      offlineRuntime,
      offlineEnrollment,
      _offlineAffordanceRevision,
    ]),
    read: _readOfflineAffordances,
  );

  NativeOfflineSettingAffordances _readOfflineAffordances() => (
    canSetUp:
        controller.phase == NativeSessionPhase.signedIn &&
        _onlineOwner != null &&
        !workspace.offlineView &&
        (offlineEnrollment.enabled ||
            (_eligibleLogoutSuccessor?.identity == controller.identityEpoch &&
                _eligibleLogoutSuccessor?.owner == _onlineOwner) ||
            (workspace.uploadOnly && offlineRuntime.snapshot != null)) &&
        !_signingOut,
    canDisable: _boundOffScope != null,
  );

  _AndroidWorkspaceChrome _readWorkspaceChrome() => (
    hasSessionIdentity: controller.session != null,
    routeBinding: (controller.identityEpoch, localLock.lockGeneration),
    offlineSettingBinding: (
      controller.identityEpoch,
      localLock.lockGeneration,
      offlineEnrollment.owner,
    ),
  );

  bool _importForeground = true;
  int _foregroundGeneration = 0;

  bool Function() _foregroundLease() {
    final generation = _foregroundGeneration;
    return () =>
        mounted &&
        _importForeground &&
        localLock.foreground &&
        _foregroundGeneration == generation;
  }

  final _foreground = ForegroundSettle();
  final _importPicker = AndroidImportPicker();
  final _exportSaver = AndroidExportSaver();
  OwnerBoundImportCoordinator? _importCoordinator;
  (int, String)? _importCoordinatorKey;
  late final localLock =
      widget.localLockOverride ?? LocalLockController(ChannelLocalLock());
  late final lockNavigation = LockNavigationObserver(localLock);
  late final NativeWorkspaceAvailability _localWorkspaceAvailability = (
    changes: Listenable.merge([workspace, offlineRuntime, localLock]),
    read: () => workspace.hasLocalView,
  );
  bool _admissionWasUnlocked = false;
  void _lockChanged() {
    final unlocked = localLock.ready && !localLock.locked;
    final justUnlocked = unlocked && !_admissionWasUnlocked;
    _admissionWasUnlocked = unlocked;
    navigationHistory.blocked = !unlocked;
    if (_workspaceInitialized &&
        (!_protectedLogoutActive ||
            (_protectedBootSettled &&
                !_signingOut &&
                !controller.protectedLogoutBlocking))) {
      workspace.localLockChanged();
      if (unlocked) unawaited(_admitWorkspace(retryIfBusy: justUnlocked));
    }
    _applyPageRoute();
  }

  // A page link opens its page only when signed in and unlocked, and only for a
  // few minutes after it arrived. It never runs an action.
  late final PageLinkInbox _pageLinks;
  String? _pendingPageRoute;
  DateTime? _pendingPageAt;
  void _pageRoute(String route) {
    _pendingPageRoute = route;
    _pendingPageAt = DateTime.now();
    _applyPageRoute();
  }

  void _applyPageRoute() {
    final route = _pendingPageRoute, at = _pendingPageAt;
    if (route == null || at == null) return;
    if (DateTime.now().difference(at) > const Duration(minutes: 10)) {
      _pendingPageRoute = null;
      return;
    }
    if (controller.phase != NativeSessionPhase.signedIn ||
        !localLock.ready ||
        localLock.locked) {
      return;
    }
    _pendingPageRoute = null;
    navigationHistory.navigate(route);
  }

  bool _workspaceInitialized = false;
  final navigationHistory = NativeNavigationHistory();
  late final NativeStartupRecovery startup;
  late final NativeDevicesService devices;
  late final BearerRequest _bearer;
  AndroidLogoutFixtureHttp? _qualificationHttp;
  late final NativePhoneRequester phoneRequester;
  late final NativePhoneApprover phoneApprover;

  @override
  void initState() {
    super.initState();
    _lockChanged();
    localLock.addListener(_lockChanged);
    _pageLinks = PageLinkInbox(onRoute: _pageRoute);
    unawaited(_pageLinks.takePending());
    WidgetsBinding.instance.addObserver(this);
    if (_usesProtectedLogoutFixture) {
      _qualificationHttp = AndroidLogoutFixtureHttp(apiOrigin);
    }
    final authPost = _qualificationHttp?.auth ?? androidJsonPost(apiOrigin);
    controller =
        widget.sessionOverride ??
        NativeSessionController(
          NativeAuth(
            post: authPost,
            keystore: AndroidKeystoreAdapter(),
            browser: CustomTabHandoff(),
            google: widget.google,
            store: _PrefsDeviceStore(),
            apiOrigin: apiOrigin,
            launchUrl: pagesNativeLaunchUrl,
            passkeys: widget.fixtureSignInPasskey ?? passkeys,
            recognition: AndroidRecognitionStore(),
            deviceLabel: androidDeviceLabel,
          ),
        );
    _bearer =
        widget.requestOverride ??
        _qualificationHttp?.bearer ??
        androidBearerRequest(apiOrigin);
    const phoneKey = AndroidPhoneRequestKey();
    bool signedOut() =>
        controller.phase == NativeSessionPhase.signedOut ||
        controller.phase == NativeSessionPhase.signInRequired;
    phoneRequester = NativePhoneRequester(
      post: (path, body) {
        if (!signedOut()) throw const NativeAuthException('already_signed_in');
        return (widget.phonePostOverride ?? authPost)(path, body);
      },
      key: phoneKey,
      custody: const ChannelPhoneRequestCustody(),
      deviceStore: _PrefsDeviceStore(),
      platform: () => platformReport(androidDeviceLabel),
      adopt: (id, publicKey) {
        if (!signedOut()) throw const NativeAuthException('already_signed_in');
        return phoneKey.adopt(id, publicKey);
      },
    );
    phoneApprover = NativePhoneApprover(
      request: _bearer,
      bearer: controller.accessToken,
      identity: () => controller.identityEpoch,
      passkeys: passkeys,
    );
    final proof = ChannelDeviceProofSource();
    final rawEnroll = ChannelPendingStore();
    startup = NativeStartupRecovery(
      request: _bearer,
      source: proof,
      store: rawEnroll, // raw: recovery holds the lock itself
    );
    devices = NativeDevicesService(
      request: _bearer,
      session: () => controller.session,
      source: proof,
      // Every other enrollment write goes through the same lock.
      enrollStore: LockedPendingStore(rawEnroll, startup.lock),
      addStore: ChannelAddPendingStore(),
      saveConfirmed: proof.saveConfirmed,
      startup: startup,
      onGrantSpent: controller.consumeEnrollGrant,
    );
    controller.addListener(_maybeRecover);
    bridge = NativeSessionBridge(
      controller,
      _bearer,
      onLogout: () => unawaited(_signOut()),
      passkeys: widget.fixtureSignInPasskey ?? passkeys,
      googleAvailability: () => widget.google.available,
      creation: passkeys,
      headerRequest:
          _qualificationHttp?.withHeaders ?? androidHeaderRequest(apiOrigin),
      deviceLabel: androidDeviceLabel,
      settingsEnabled: true,
      realtimeConnector:
          widget.realtimeOverride ?? androidRealtimeConnector(apiOrigin),
      verifyWaitConnector: ioRealtimeConnector(
        Uri.parse('$apiOrigin/auth/native/google/verify/wait')
            .replace(scheme: 'wss'),
      ),
    );
    offlineRuntime = NativeOfflineWorkspaceRuntime(
      clock:
          widget.workspaceClock ?? () => DateTime.now().millisecondsSinceEpoch,
      foregroundGeneration: () => _foregroundGeneration,
    );
    workspace = NativeWorkspaceCoordinator(
      admission: NativeWorkspaceAdmission(),
      custody: AndroidSeedCustody(),
      keys: AndroidWrappingKeyStore(),
      runtime: offlineRuntime,
      locallyUnlocked: () =>
          localLock.ready && !localLock.locked && localLock.foreground,
      locallyMayPresent: () => localLock.mayPresent,
      foregroundGeneration: () => _foregroundGeneration,
    );
    controller.prepareColdRenewalView = _prepareColdRenewalDisplay;
    const seedChannel = MethodChannel('app.otpanda/seed-custody');
    final seedNative = SeedSyncChannel(seedChannel);
    offlineDisableReporter = SeedDisableReporter(
      list: seedNative.disableNotices,
      acknowledge: seedNative.acknowledgeDisabled,
      post: bridge.reportOfflineDisabled,
      onAcknowledged: (_) => _offlineReportAcknowledged.value++,
    );
    final statusNative = _statusNative = SeedStatusChannel(seedChannel);
    final statusTransport = _usesProtectedLogoutFixture
        ? SeedStatusHttp.loopbackFixture(Uri.parse(apiOrigin))
        : SeedStatusHttp();
    offlineStatus = SeedStatusCoordinator(
      statusTransport,
      statusNative,
      onRetired: _automaticRetirementObserved,
      onKeyLoss: eraseUnreadableOfflineCopies,
      onNativeStateChanged: _observeNativeWorkspaceAfterStatus,
    );
    final seedApi = SeedEnrollmentHttp(
      post: bridge.seedEnrollmentPost,
      statusTransport: statusTransport,
      signStatus:
          ({
            required owner,
            required keyId,
            required challenge,
            required expiresAt,
          }) => statusNative.signStatus(
            owner: owner,
            askedKeyId: keyId,
            challenge: challenge,
            expiresAt: expiresAt,
          ),
    );
    offlineRuntime.onKeyLoss = eraseUnreadableOfflineCopies;
    offlineEnrollment = NativeOfflineEnrollment(
      enrollment: SeedEnrollmentCoordinator(
        native: SeedEnrollmentNativeAdapter(seedNative),
        api: seedApi,
        passkey: SeedPasskeyStepUp(widget.fixtureSeedPasskey ?? passkeys),
        isCurrent: _enrollmentCurrent,
        fixtureDiagnostic: widget.fixtureSeedPasskey == null
            ? null
            : (step) => debugPrint('LOGOUT_FIXTURE $step'),
      ),
      custody: AndroidSeedCustody(),
      sync: seedNative,
      onRetired: offlineRuntime.retireLocalCodesThrough,
      onAutomaticRetired: _automaticRetirementObserved,
      onEraseCheck: offlineRuntime.setEraseCheck,
      onLocalDisabled: _localOfflineDisabled,
      allowManualEnable: _manualEnableBound,
      prepareExplicitLogoutSuccessor: _protectedLogoutActive
          ? (owner, epoch) =>
                _prepareLogoutSuccessor(owner, epoch, automatic: false)
          : null,
      prepareGrantedLogoutSuccessor: _protectedLogoutActive
          ? (owner, epoch) =>
                _prepareLogoutSuccessor(owner, epoch, automatic: true)
          : null,
      runExplicitEnrollment: offlineDisableReporter.duringExplicitEnrollment,
      isCurrent: _enrollmentCurrent,
      hasLocalAuthority: _hasLocalOfflineAuthority,

      installId: () =>
          SeedInstallId(SeedInstallIdChannelStore(seedChannel)).get(),
    );
    offlinePull = SeedSyncCoordinator(
      api: SeedSyncHttp(post: bridge.seedPullPost),
      native: SeedSyncNativeAdapter(seedNative),
      custody: AndroidSeedCustody(),
      onStage: _setupStage,
      onDiagnostic: widget.fixtureSeedPasskey == null
          ? null
          : (step) => debugPrint('LOGOUT_FIXTURE $step'),
      // Cancel is the user's stop: the run's own between-steps check sees it
      // and ends before the atomic publish, so nothing partial is left behind.
      current: (owner) async =>
          !offlineSetupProgress.cancelRequested &&
          await _currentOfflineOwner(owner),
    );
    offlineEnrollment.addListener(_offlineEnrollmentChanged);
    workspace.addListener(_workspaceChanged);
    offlineRuntime.addListener(_workspaceChanged);
    bool Function() queueAuthority() {
      final scope = workspace.scope;
      final foreground = _foregroundLease();
      final lock = localLock.lockGeneration,
          identity = controller.identityEpoch;
      return () =>
          foreground() &&
          !_signingOut &&
          scope != null &&
          identical(workspace.scope, scope) &&
          _onlineOwner == scope.owner &&
          localLock.ready &&
          !localLock.locked &&
          localLock.foreground &&
          localLock.lockGeneration == lock &&
          controller.identityEpoch == identity &&
          controller.phase == NativeSessionPhase.signedIn &&
          offlineRuntime.snapshot?.ownerId == scope.owner &&
          (workspace.uploadOnly || offlineRuntime.canPresentOrEdit) &&
          offlineRuntime.syncStore != null;
    }

    Future<bool> Function() verifyQueue() {
      final scope = workspace.scope;
      final current = queueAuthority();
      return () async =>
          scope != null &&
          current() &&
          await workspace.verifyMountedAuthority(
            scope,
            permitRetiredUpload: true,
          ) &&
          current();
    }

    bridge.captureLocalWorkspace = () {
      final scope = workspace.scope;
      final foreground = _foregroundLease();
      final identity = controller.identityEpoch,
          lock = localLock.lockGeneration;
      bool current() =>
          foreground() &&
          !_signingOut &&
          scope != null &&
          identical(workspace.scope, scope) &&
          offlineRuntime.canPresentOrEdit &&
          controller.identityEpoch == identity &&
          localLock.lockGeneration == lock;
      return (
        current: current,
        verify: () async =>
            scope != null &&
            current() &&
            await workspace.verifyMountedAuthority(
              scope,
              permitRetiredUpload: false,
            ) &&
            current(),
      );
    };
    workspaceSync = NativeWorkspaceSyncMount(
      runtime: offlineRuntime,
      captureForegroundAuthority: _foregroundLease,
      request: (path, body) => bridge.workspaceMetadataPost(
        path,
        body,
        current: queueAuthority(),
        verify: verifyQueue(),
      ),
      bootstrap: (path) =>
          bridge.workspaceBootstrapGet(path, verify: verifyQueue()),
      organizationRefresh: () =>
          bridge.workspaceOrganizationGet(verify: verifyQueue()),
      upload: (path, body) => bridge.transferPost(
        path,
        body,
        current: queueAuthority(),
        verify: verifyQueue(),
      ),
    );
    bridge.offlineTextEdit = workspaceSync.queueTextEdit;
    bridge.offlineDelete = workspaceSync.queueDelete;
    workspaceSync.deleteRemote = bridge.deleteEntryRemote;
    workspaceSync.restoreRemote = (entryId) async {
      try {
        return await bridge.restoreEntryRemote(entryId);
      } catch (_) {
        return (status: 0, ok: false);
      }
    };
    // Queued deletions are shown in Recently deleted, with the label this device
    // still holds, until the server takes them (app#715).
    bridge.queuedDeletes = () => [
      for (final row in offlineRuntime.queuedDeletedEntries())
        DeletedEntry(
          id: row.id,
          label: row.label,
          deletedAt: DateTime.fromMillisecondsSinceEpoch(
            row.queuedAtMs,
            isUtc: true,
          ),
          // The server's 48 hours start when it takes the delete, so this is
          // only a placeholder the page never counts down while it is pending.
          expiresAt: DateTime.fromMillisecondsSinceEpoch(
            row.queuedAtMs + const Duration(hours: 48).inMilliseconds,
            isUtc: true,
          ),
          pendingSync: true,
        ),
    ];
    bridge.restoreQueuedDelete = workspaceSync.restoreQueuedDelete;
    bridge.organizationReadScope = () {
      final identity = controller.identityEpoch;
      final foreground = _foregroundLease();
      final generation = localLock.lockGeneration;
      final scope = workspace.scope;
      final owner = scope?.owner;
      final hadSnapshot =
          offlineRuntime.canPresentOrEdit &&
          owner != null &&
          offlineRuntime.snapshot?.ownerId == owner;
      bool stillSameGeneration() =>
          foreground() &&
          controller.identityEpoch == identity &&
          localLock.lockGeneration == generation &&
          identical(workspace.scope, scope);
      if (!hadSnapshot) {
        return (
          current: stillSameGeneration,
          cached: () => null,
          observe: (_) {},
        );
      }
      bool current() =>
          stillSameGeneration() &&
          offlineRuntime.canPresentOrEdit &&
          offlineRuntime.snapshot?.ownerId == owner;
      return (
        current: stillSameGeneration,
        cached: () => current() ? workspaceSync.savedOrganizationBody() : null,
        observe: (body) {
          if (current() && _onlineOwner == owner) {
            workspaceSync.observeOrganization(body);
          }
        },
      );
    };
    bridge.offlineAddTotp = workspaceSync.addOneKeyOffline;
    // The mounted Codes view already owns its fresh local-only proof lane.
    // Its ordinary batch bridge must not generate those keys a second time.
    bridge.offlineOrganizationSave = workspaceSync.saveOrganizationOffline;
    workspaceSync.onOrganizationRollback = (count) =>
        _organizationRollbacks.value += count;
    // A queued deletion the server refused is a lost offline change like any
    // other: it uses the same warning surface, and the entry comes back. A
    // restore the server refused is the same kind of loss, and the deletion
    // stands, so it warns the same way (app#722 review).
    workspaceSync.onQueueUnreadable = () => _queueUnreadable.value += 1;
    workspaceSync.onDeleteDropped = (_) => _organizationRollbacks.value += 1;
    workspaceSync.onRestoreDropped = (_) => _organizationRollbacks.value += 1;
    bridge.refreshEntryList = () async {
      // A workspace retired for upload cannot read the account's lists; every
      // read would be refused by the upload gate. The rebuild waits for a real
      // admission instead (app#723).
      if (workspace.uploadOnly) return;
      try {
        await workspaceSync.refreshFromServer();
      } catch (_) {}
    };
    bridge.entryDeleted = workspaceSync.confirmEntryDeleted;
    // The snapshot rebuild reads the live five endpoints: the bootstrap has no
    // entry fields and no shared entries, so only this read can add a restored
    // entry or drop a deleted one (app#723).
    workspaceSync.liveSnapshot = () async {
      final scope = workspace.scope;
      if (scope == null) return null;
      final foreground = _foregroundLease(),
          identity = controller.identityEpoch,
          generation = localLock.lockGeneration;
      bool stillCurrent() =>
          mounted &&
          foreground() &&
          controller.identityEpoch == identity &&
          localLock.lockGeneration == generation &&
          identical(workspace.scope, scope);
      if (!stillCurrent()) return null;
      try {
        return await readLiveWorkspaceSnapshot(
          bridge,
          clock: () => DateTime.now().millisecondsSinceEpoch,
          owner: scope.owner,
          install: scope.install,
          epoch: scope.epoch,
          stillCurrent: stillCurrent,
        );
      } catch (_) {
        return null;
      }
    };
    workspaceSync.onOrganizationReconciled = (body) {
      final scope = workspace.scope;
      if (mounted &&
          offlineRuntime.canPresentOrEdit &&
          scope != null &&
          offlineRuntime.snapshot?.ownerId == scope.owner &&
          _onlineOwner == scope.owner) {
        _reconciledOrganization.value = (
          owner: scope.owner,
          scope: scope,
          body: body,
        );
      }
    };
    bridge.unsyncedWork = workspaceSync.pendingCount;
    _workspaceInitialized = true;
    _watchRouteChrome();
    localLock.recovery = NativeLocalLockRecovery(
      platform: ChannelLocalRecovery(),
      bearer: controller.accessToken,
    );
    bridge.assignment = NativeAssignmentDriver(
      post: bridge.assignmentPost,
      source: proof,
      identity: assignmentIdentity(
        readSession: () async {
          try {
            final r = await bridge.read('/v1/manage/session');
            if (r.status != 200) return null;
            final j = jsonDecode(r.body);
            return j is Map<String, dynamic> ? j : null;
          } catch (_) {
            return null;
          }
        },
        deviceId: () => controller.session?.deviceId,
        source: proof,
        post: bridge.deviceKeyPost,
      ),
    );
    bridge.rules = NativeRuleDriver(
      post: bridge.rulePost,
      source: proof,
      identity: assignmentIdentity(
        readSession: () async {
          try {
            final r = await bridge.read('/v1/manage/session');
            if (r.status != 200) return null;
            final j = jsonDecode(r.body);
            return j is Map<String, dynamic> ? j : null;
          } catch (_) {
            return null;
          }
        },
        deviceId: () => controller.session?.deviceId,
        source: proof,
        post: bridge.deviceKeyPost,
      ),
    );
    if (_protectedLogoutActive) _configureProtectedLogout();
    Future.wait([widget.google.probe(), passkeys.probe()])
        .whenComplete(_finishNativeBoot);
  }

  // Per session (see NativeStartupRecovery):
  // sign-out or another session clears and discards; offline changes nothing.
  final _lockSession = NativeLocalLockSessionBoundary();
  void _maybeRecover() {
    if (_lockSession.update(
      controller.session?.deviceId,
      signedOut:
          controller.phase == NativeSessionPhase.signedOut ||
          controller.phase == NativeSessionPhase.signInRequired,
    )) {
      localLock.sessionChanged();
    }
    // Only a real sign-out or sign-in-required clears state and the retry
    // floor. unknown (starting) and offline are transient: nothing changes.
    if (controller.phase != NativeSessionPhase.signedIn) {
      _admissionSessionBoundary++;
      _onlineOwner = null;
      final scope = workspace.scope;
      if (controller.phase == NativeSessionPhase.offline &&
          scope != null &&
          !_signingOut) {
        if (!_hasLocalOfflineAuthority(scope.owner)) {
          offlineEnrollment.bindOwner(null);
        }
        unawaited(_readBoundOfflineAuthority(scope));
      } else {
        _boundOffScope = null;
        _pendingOffCheck = null;
        offlineEnrollment.bindOwner(null);
      }
    }
    switch (controller.phase) {
      case NativeSessionPhase.signedIn:
        unawaited(_admitWorkspace());
        devices.sessionChanged(controller.session);
        startup.sessionChanged(controller.session);
        _applyPageRoute();
      case NativeSessionPhase.signedOut:
      case NativeSessionPhase.signInRequired:
        navigationHistory.clear();
        devices.sessionChanged(null);
        startup.sessionChanged(null);
      case NativeSessionPhase.unknown:
      case NativeSessionPhase.offline:
        break;
    }
  }

  Future<void> _resumeSeedStatus(bool Function() foreground) async {
    bool ready() =>
        mounted &&
        foreground() &&
        _rootPresentation.read(_androidBootReady) &&
        !_nativeSignOutBootPending &&
        !NativeSessionController.isolateSignOutPending &&
        (!_protectedLogoutActive ||
            (_protectedBootSettled && !controller.protectedLogoutBlocking));
    if (!ready()) return;
    try {
      if (await const AndroidKeystoreAdapter().nativeSignOutPending() ||
          !ready()) {
        return;
      }
      // Native status actions also check the lease at worker claim. A sweep
      // can have a network await between this check and a later status purge.
      await offlineStatus.checkAll();
    } catch (_) {
      // Without current readiness, leave any existing settlement to a later sweep.
    }
  }

  // Foreground-only realtime: only a resumed app holds the socket.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _importForeground = state == AppLifecycleState.resumed;
    if (!_importForeground) {
      _foregroundGeneration++;
      if (_workspaceInitialized) workspaceSync.foregroundAway();
    }
    _foreground.update(state);
    if (state == AppLifecycleState.resumed) {
      bridge.realtimeSetForeground(true);
      final foreground = _foregroundLease();
      // The lock widget receives the same lifecycle event. Read its current
      // foreground/lock state after that observer has had its turn, instead
      // of mistaking an inactive shade for a new locked workspace.
      scheduleMicrotask(() {
        if (!foreground()) return;
        unawaited(_resumeSeedStatus(foreground));
        if (_protectedLogoutActive &&
            (!_protectedBootSettled ||
                _signingOut ||
                controller.protectedLogoutBlocking)) {
          return;
        }
        workspace.localLockChanged();
        workspaceSync.foregroundRestored();
        unawaited(_admitWorkspace(retryIfBusy: true));
      });
    } else if (state != AppLifecycleState.inactive) {
      bridge.realtimeSetForeground(false);
      // The workspace's read/write lease remains foreground-only. Keep only
      // its existing presentation authority through the app-lock grace.
      if (state == AppLifecycleState.detached ||
          !localLock.mayPresent ||
          workspace.uploadOnly) {
        workspace.lock();
      }
    }
  }

  @override
  void dispose() {
    _routeChrome.close();
    _rootPresentation.dispose();
    _offlineAffordanceClosed = true;
    _offlineAffordanceRevision.dispose();
    _qualificationHttp?.close();
    WidgetsBinding.instance.removeObserver(this);
    controller.removeListener(_maybeRecover);
    if (controller.prepareColdRenewalView == _prepareColdRenewalDisplay) {
      controller.prepareColdRenewalView = null;
    }
    _preparedColdDisplay = null;
    final stopSignOut = _requestNativeSignOutStop;
    if (stopSignOut != null) unawaited(stopSignOut());
    if (_ownsController) controller.dispose();
    startup.dispose();
    devices.dispose();
    bridge.disposeRealtime();
    _foreground.dispose();
    _offlineReportAcknowledged.dispose();
    _importPicker.cancel();
    _pageLinks.dispose();
    workspace.removeListener(_workspaceChanged);
    offlineRuntime.removeListener(_workspaceChanged);
    workspaceSync.dispose();
    _organizationRollbacks.dispose();
    _queueUnreadable.dispose();
    _reconciledOrganization.dispose();
    offlineEnrollment.removeListener(_offlineEnrollmentChanged);
    offlineEnrollment.dispose();
    workspace.dispose();
    offlineRuntime.dispose();
    navigationHistory.dispose();
    localLock.removeListener(_lockChanged);
    lockNavigation.dispose();
    localLock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _nativeSignOutBootPending
      ? ThemeScope(
          controller: appThemeController,
          builder: (context, light, dark, mode) => MaterialApp(
            title: 'OTPanda',
            debugShowCheckedModeBanner: false,
            theme: light,
            darkTheme: dark,
            themeMode: mode,
            home: Scaffold(
              body: SafeArea(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _nativeSignOutStatusUnknown
                              ? 'Could not check whether sign-out cleanup is finished.'
                              : 'This device is still finishing sign-out.',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 12),
                        TextButton(
                          onPressed: _finishNativeBoot,
                          child: const Text('Check again'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        )
      : _nativeAppView(context);

  Widget _nativeAppView(BuildContext context) =>
      _rootPresentation.read(_androidBootReady)
      ? NativeApp(
          navigatorObservers: [lockNavigation],
          appWrapper: (context, child) =>
              NativeAppLock(controller: localLock, child: child),
          controller: controller,
          googleAvailable: widget.google.available,
          version: const String.fromEnvironment('APP_VERSION'),
          authBridge: bridge,
          onPhoneSignIn: (context) {
            if (controller.phase != NativeSessionPhase.signedOut &&
                controller.phase != NativeSessionPhase.signInRequired) {
              return;
            }
            final epoch = controller.identityEpoch;
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (pageContext) => PhoneSigninRequesterPage(
                  start: phoneRequester.start,
                  restart: phoneRequester.restart,
                  watch: (changed) => phoneRequester.watch(
                    connect:
                        widget.phoneConnectOverride ??
                        ioRealtimeConnector(
                          Uri.parse('$apiOrigin/auth/phone-signin/wait')
                              .replace(scheme: 'wss'),
                        ),
                    changed: changed,
                  ),
                  claim: () async {
                    if (controller.identityEpoch != epoch) {
                      throw const NativeAuthException('session_changed');
                    }
                    try {
                      final session = await phoneRequester.claim();
                      if (controller.identityEpoch != epoch) {
                        throw const NativeAuthException('session_changed');
                      }
                      controller.adoptPhoneSession(session);
                    } catch (_) {
                      if (controller.identityEpoch != epoch ||
                          controller.phase == NativeSessionPhase.signedIn) {
                        rethrow;
                      }
                      // An atomic OS commit can succeed before record cleanup
                      // fails. Renew with the actual active key before calling
                      // this an interrupted sign-in. Never start a second one.
                      await controller.start();
                      if (controller.phase != NativeSessionPhase.signedIn) {
                        rethrow;
                      }
                    }
                    if (pageContext.mounted) Navigator.of(pageContext).pop();
                  },
                ),
              ),
            );
          },
          localWorkspace: _localWorkspaceAvailability,
          signedInBuilder: (context) => NativeNavigation(
            history: navigationHistory,
            builder: (context, route, navigate) {
              final session = controller.session;
              final identityEpoch = controller.identityEpoch;
              final lockGeneration = localLock.lockGeneration;
              bool localPresentation() =>
                  mounted &&
                  !_signingOut &&
                  localLock.mayPresent &&
                  controller.identityEpoch == identityEpoch &&
                  localLock.lockGeneration == lockGeneration &&
                  workspace.hasPresentationView;
              Future<bool> importCurrent() async =>
                  mounted &&
                  _importForeground &&
                  controller.identityEpoch == identityEpoch &&
                  controller.session?.deviceId == session?.deviceId &&
                  controller.phase == NativeSessionPhase.signedIn &&
                  localLock.ready &&
                  !localLock.locked &&
                  localLock.lockGeneration == lockGeneration;
              // Sharing guard: live lock state, no build-time lockGeneration.
              // The generation rotates on every auto-lock and unlock, and this
              // subtree is not rebuilt then, so comparing against the captured
              // value made every sharing call answer 503 after one lock cycle
              // (#434). bridge.sharingPost still checks identity per request.
              Future<bool> sharingCurrent() async =>
                  mounted &&
                  _importForeground &&
                  controller.identityEpoch == identityEpoch &&
                  controller.session?.deviceId == session?.deviceId &&
                  controller.phase == NativeSessionPhase.signedIn &&
                  localLock.ready &&
                  !localLock.locked;
              // Export-only: the passkey sheet and the file chooser hand their
              // result back before Flutter reports `resumed`. Wait (bounded) for
              // it, then run the same identity checks as importCurrent.
              Future<bool> exportCurrent() async {
                await _foreground.settled();
                return importCurrent();
              }

              final coordinatorKey = (identityEpoch, lockGeneration);
              if (session != null && _importCoordinatorKey != coordinatorKey) {
                _importCoordinatorKey = coordinatorKey;
                _importCoordinator = OwnerBoundImportCoordinator(
                  deviceId: session.deviceId,
                  current: importCurrent,
                  readSession: () async {
                    final r = await bridge.read('/v1/manage/session');
                    return (status: r.status, body: r.body);
                  },
                  post: bridge.transferPost,
                  journal: ChannelImportJournal(),
                  offline: () =>
                      controller.phase == NativeSessionPhase.offline ||
                      workspace.offlineView,
                  localAdd: (accounts) async {
                    final current = _foregroundLease();
                    final ok = await offlineRuntime.addKeysOffline(
                      accounts,
                      isCurrent: current,
                    );
                    if (ok && current()) workspaceSync.nudge();
                    return ok;
                  },
                );
              }
              // This view selects widget lifetimes only. Command captures
              // above and their current checks still read the live controllers.
              final chrome = _routeChrome.read();
              final transferDevice = session?.deviceId;
              final page = BrowserAccountPage(
                clock: widget.workspaceClock,
                // Android retries automatically; its bridge has no manual restore.
                showManualSettingsRestore: !Platform.isAndroid,
                pendingSignIns: !chrome.hasSessionIdentity
                    ? null
                    : ClientSecondFactorPending(
                        key: ValueKey(chrome.routeBinding),
                        approver: bridge,
                        realtime: bridge,
                      ),
                bridge: bridge,
                sharingIdentity: chrome.routeBinding,
                sharingClient: !chrome.hasSessionIdentity
                    ? null
                    : SharingClient(
                        BoundSharingTransport(
                          current: sharingCurrent,
                          send: bridge.sharingPost,
                        ),
                      ),
                importSaver: _importCoordinator,
                transferPageBuilder:
                    !chrome.hasSessionIdentity || transferDevice == null
                    ? null
                    : (existing, refresh) => VerifiedImportFlow(
                        key: ValueKey(chrome.routeBinding),
                        deviceId: transferDevice,
                        coordinator: _importCoordinator,
                        existing: existing,
                        onSaved: refresh,
                        readFile: () => guardedImportFile(
                          current: importCurrent,
                          pick: _importPicker.pick,
                          settle: _foreground.settled,
                        ),
                        current: importCurrent,
                        readSession: () async {
                          final r = await bridge.read('/v1/manage/session');
                          return (status: r.status, body: r.body);
                        },
                        post: bridge.transferPost,
                        journal: ChannelImportJournal(),
                        exportPage: NativeExportFlow(
                          deviceId: transferDevice,
                          current: exportCurrent,
                          readSession: () async {
                            final r = await bridge.read('/v1/manage/session');
                            return (status: r.status, body: r.body);
                          },
                          saveFileLive: (name, text, live) => _exportSaver.save(
                            name,
                            text,
                            () async =>
                                live() && await exportCurrent() && live(),
                          ),
                          post: bridge.exportPost,
                          passkeys: passkeys,
                        ),
                      ),
                takeColdRenewalDisplay: (owner) => _takeColdRenewalDisplay(
                  owner,
                  session,
                  identityEpoch,
                  localPresentation,
                ),
                mayRetainLocalDisplay: localPresentation,
                localWorkspaceCodes: (owner, {periodStarts}) async {
                  // A cold offline renewal has no in-memory server session.
                  // Only this local-only callback may instead use the
                  // already-discovered, unlocked workspace for this owner.
                  final localScope = session == null ? workspace.scope : null;
                  final localLockGeneration = localLock.lockGeneration;
                  bool sameSession() {
                    if (!mounted || controller.identityEpoch != identityEpoch) {
                      return false;
                    }
                    if (session != null) {
                      return (controller.phase == NativeSessionPhase.signedIn ||
                              controller.phase == NativeSessionPhase.offline) &&
                          controller.session?.deviceId == session.deviceId;
                    }
                    return controller.phase == NativeSessionPhase.offline &&
                        controller.session == null &&
                        localScope != null &&
                        identical(workspace.scope, localScope) &&
                        localScope.owner == owner;
                  }

                  bool sameUnlockedSession() =>
                      sameSession() &&
                      !_signingOut &&
                      localLock.lockGeneration == localLockGeneration &&
                      localLock.mayPresent;
                  bool present() =>
                      sameUnlockedSession() && workspace.hasPresentationView;
                  bool current() =>
                      localLock.foreground && sameUnlockedSession();
                  if (!current()) return null;
                  final answer = await workspace.readLocalDisplay(
                    owner,
                    periodStarts: periodStarts,
                  );
                  if (answer == null || !current() || !answer.current()) {
                    return null;
                  }
                  return (
                    codes: answer.codes,
                    invalidated: answer.invalidated,
                    current: () => current() && answer.current(),
                    present: () => present() && answer.present(),
                  );
                },
                cachedOrganizationChanges: offlineRuntime,
                offlineReadiness: workspace.offlineReadiness,
                offlineSetupProgress: offlineSetupProgress,
                requestOfflinePull: () => unawaited(_pullOfflineCodes()),
                // Positive-only tag: real local generation, never a catalog
                // row, an enrollment or a server session flag.
                organizationRollbacks: _organizationRollbacks,
                queueUnreadable: _queueUnreadable,
                captureWorkspaceStamp: () {
                  final scope = workspace.scope;
                  if (scope == null) return null;
                  return (
                    removals: workspaceSync.localRemovals,
                    installId: scope.install,
                    epoch: scope.epoch,
                  );
                },
                publishSnapshot: workspaceSync.adoptLiveRead,
                refreshOrganization:
                    workspaceSync.refreshOrganizationFromServer,
                reconciledOrganization: _reconciledOrganization,
                organizationAdmissionChanges: workspace,
                organizationAdmission: () {
                  if (!offlineRuntime.canPresentOrEdit) return null;
                  final scope = workspace.scope;
                  final owner = scope?.owner;
                  if (controller.identityEpoch != identityEpoch ||
                      localLock.lockGeneration != lockGeneration ||
                      owner == null ||
                      offlineRuntime.snapshot?.ownerId != owner) {
                    return null;
                  }
                  return (owner: owner, token: scope!);
                },
                cachedOrganizationAllowed: (owner) =>
                    workspace.hasLocalView &&
                    controller.identityEpoch == identityEpoch &&
                    localLock.lockGeneration == lockGeneration &&
                    workspace.scope?.owner == owner,
                cachedOrganizationPresentationAllowed: (owner) =>
                    workspace.hasPresentationView &&
                    !_signingOut &&
                    controller.identityEpoch == identityEpoch &&
                    localLock.lockGeneration == lockGeneration &&
                    workspace.scope?.owner == owner,
                cachedOrganizationRead: (owner) async {
                  final scope = workspace.scope;
                  final foreground = _foregroundLease();
                  bool current() =>
                      foreground() &&
                      !_signingOut &&
                      workspace.hasLocalView &&
                      controller.identityEpoch == identityEpoch &&
                      localLock.lockGeneration == lockGeneration &&
                      identical(workspace.scope, scope) &&
                      scope?.owner == owner;
                  if (scope == null ||
                      !current() ||
                      !await workspace.verifyMountedAuthority(
                        scope,
                        permitRetiredUpload: false,
                      ) ||
                      !current()) {
                    return null;
                  }
                  final view = workspaceSync.captureOrganizationProjection();
                  if (view == null) return null;
                  final enqueue = view.enqueue;
                  return CachedOrganizationView(
                    view.body,
                    ownedEntryIds: view.ownedIds,
                    preferWhenRestored: view.optimistic,
                    enqueue: enqueue == null
                        ? null
                        : (draft) async =>
                              current() &&
                              await workspace.verifyMountedAuthority(
                                scope,
                                permitRetiredUpload: false,
                              ) &&
                              current() &&
                              enqueue(draft),
                  );
                },
                initialCodesFrequency: workspace.initialCodesFrequency,
                onWorkspaceReady: workspace.bind,
                onWorkspaceClosed: workspace.unbind,
                localDeviceUnlockSetting: LocalLockSetting(
                  controller: localLock,
                ),
                localSecuritySetting: NativeOfflineSetting(
                  key: ValueKey(chrome.offlineSettingBinding),
                  readinessIdentity: _offlineSettingScope,
                  enrollment: offlineEnrollment,
                  affordances: _offlineAffordances,
                  setupProgress: offlineSetupProgress,
                  captureDisable: _captureOfflineDisable,
                  readiness: _readOfflineSetting,
                  readinessChanges: _offlineSettingChanges,
                  pendingOfflineWork: () => workspaceSync.pendingCount(),
                  pendingOfflineKeys: () =>
                      offlineRuntime.pendingAddIds.isNotEmpty,
                  discardPendingOfflineWork: () {
                    final owner = workspace.scope?.owner;
                    return owner == null
                        ? Future<bool>.value(false)
                        : offlineRuntime.discardPendingLocalWork(owner);
                  },
                ),
                // Local enrollment and confirmed server retirement are
                // different events. A pre-ack read cannot settle retirement.
                statusRefreshListenable: _recoveryRefresh,
                // Planned phone sign-in lives in Settings > Sign-in methods; missing
                // adapters fail honestly on its page.
                phoneSignIn: Column(
                  children: [
                    PhoneSignInScannerEntry(
                      onOpen: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => PhoneSigninInstantScanner(
                            onApprove: phoneApprover.approve,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                navigation: route,
                onNavigate: navigate,
                accountOnly: true,
                signOutEnabled: true,
                captureSettingsDeviceSignOut: _captureSettingsDeviceSignOut,
                workspaceEnabled: true,
                // Runtime enrolled-device proof is still required.
                assignmentEnabled: nativeAuthEnabled,
                // Own switch: needs the server's native entry routes.
                entryEditEnabled: true,
                entryDomainsEnabled: true,
              );
              return page;
            },
          ),
        )
      : const SizedBox.shrink();
}

// Device id is not a secret, but it only has meaning with the Keystore key.
// Stored via the native channel's SharedPreferences-backed store.
class _PrefsDeviceStore implements NativeSecureStore {
  @override
  Future<String?> readDeviceId() async =>
      nativeChannel.invokeMethod<String>('readDeviceId');
  @override
  Future<void> writeDeviceId(String id) =>
      nativeChannel.invokeMethod('writeDeviceId', {'id': id});
  @override
  Future<void> clear() => nativeChannel.invokeMethod('clearDeviceId');
}
