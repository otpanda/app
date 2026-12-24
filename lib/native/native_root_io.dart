import 'dart:async';
import 'dart:math' show Random;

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
import 'offline_setup_binding.dart';

import 'dart:convert';

import '../offline_totp/android_seed_custody.dart';
import '../offline_totp/seed_install_id.dart';
import '../offline_totp/seed_install_id_channel.dart';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart' show kDebugMode;

import '../offline_totp/android_wrapping_key_store.dart';
import '../offline_totp/native_offline_workspace_runtime.dart';
import 'native_workspace_admission.dart';
import 'native_admission_handoff.dart';
import 'native_workspace_coordinator.dart';
import 'native_workspace_sync_mount.dart';
import 'native_offline_enrollment.dart';
import '../offline_totp/seed_disable_reporter.dart';
import '../offline_totp/seed_sync_coordinator.dart';
import '../offline_totp/seed_sync_http.dart';
import 'native_offline_setting.dart';
import 'native_offline_setup_dialog.dart';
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

import '../browser_account_page.dart';
import '../recovery_panel.dart' show OfflineDeviceProof;
import '../local_codes_display.dart';
import '../browser_session_contract.dart' show ScopedSignOutResult;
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
  bool? atomicOfflineSetup,
}) => _Boot(
  google: AndroidGoogleSource(),
  sessionOverride: session,
  requestOverride: request,
  phonePostOverride: phonePost,
  phoneConnectOverride: phoneConnect,
  realtimeOverride: realtimeConnector,
  localLockOverride: localLock,
  workspaceClock: workspaceClock,
  atomicOfflineSetup: atomicOfflineSetup,
);

/// Installed localhost fixture only. Substitute the disposable passkey
/// provider; app navigation, auth, admission, Keystore and SQLCipher are real.
@visibleForTesting
Widget buildAndroidLogoutQualificationRoot(
  PasskeyAssertionSource fixturePasskey, {
  PasskeyAssertionSource? fixtureSignInPasskey,
  bool holdFixtureWriterClose = false,
  bool holdFixtureGrantedSuccessorStage = false,
  Duration? holdFixtureBindingRead,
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
    holdFixtureBindingRead: holdFixtureBindingRead,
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
    this.atomicOfflineSetup,
    this.fixtureSeedPasskey,
    this.fixtureSignInPasskey,
    this.holdFixtureWriterClose = false,
    this.holdFixtureGrantedSuccessorStage = false,
    this.holdFixtureBindingRead,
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
  final bool? atomicOfflineSetup;
  final PasskeyAssertionSource? fixtureSeedPasskey;
  final PasskeyAssertionSource? fixtureSignInPasskey;
  final bool holdFixtureWriterClose;
  final bool holdFixtureGrantedSuccessorStage;

  /// Test seam: delay this long before the guarded admission read, so a
  /// fixture can observe the screen while authority is not yet available.
  /// The read itself, its checks and its reply are unchanged.
  final Duration? holdFixtureBindingRead;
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
  bool canSetUpOffline,
  bool canDisableOffline,
  bool hasSessionIdentity,
  (int, String) routeBinding,
  (int, String, String?) offlineSettingBinding,
});

final _androidReadWorkspaceChrome =
    Provider<_AndroidWorkspaceChrome Function()>(
      (ref) => throw StateError('Android root scope required'),
      dependencies: const [],
    );
final _androidWorkspaceChrome = Provider<_AndroidWorkspaceChrome>(
  (ref) => ref.watch(_androidReadWorkspaceChrome)(),
  dependencies: [_androidReadWorkspaceChrome],
);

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
  final _reconciledOrganization =
      ValueNotifier<({String owner, Object scope, String body})?>(null);
  final _admissionQueue = NativeAdmissionQueue();
  bool Function()? _queuedLocalOffRead;
  late final NativeOfflineEnrollment offlineEnrollment;
  late final SeedStatusCoordinator offlineStatus;
  late final SeedDisableReporter offlineDisableReporter;
  final _offlineReportAcknowledged = ValueNotifier(0);
  late final Listenable _recoveryRefresh = Listenable.merge([
    offlineEnrollment,
    _offlineReportAcknowledged,
  ]);
  late final SeedSyncCoordinator offlinePull;
  // Qualify against the matching API and installed Android tests before
  // enabling this for regular builds. This switch never requests a release.
  bool get _atomicOfflineSetup =>
      widget.atomicOfflineSetup ??
      const bool.fromEnvironment('OTPANDA_ATOMIC_OFFLINE_SETUP');
  final _manualSetupStore = AndroidSeedCustody();
  SeedSyncTransfer? _manualSetup;
  bool _pulling = false;

  Future<bool> _passiveOfflineSetupAllowed(String owner) async {
    if (!_atomicOfflineSetup) return true;
    if (_manualSetup != null) return false;
    try {
      return !await _manualSetupStore.manualSetupPending(owner) &&
          _manualSetup == null;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _recoverAbandonedSetupAfterPublication(
    NativeWorkspaceScope scope,
    bool Function() isCurrent,
  ) async {
    final device = controller.session?.deviceId;
    final foreground = _foregroundLease();
    final lock = localLock.lockGeneration;
    bool current() =>
        isCurrent() &&
        foreground() &&
        !localLock.locked &&
        localLock.lockGeneration == lock &&
        controller.session?.deviceId == device &&
        _hasLocalOfflineAuthority(scope.owner);
    if (device == null || !current()) return false;
    final pinned = <String, Object>{
      'owner': scope.owner,
      'install': scope.install,
      'device': device,
      'epoch': scope.epoch,
      'namespace': scope.namespace,
    };
    try {
      final attempt = await _manualSetupStore.recoverableManualSetup(pinned);
      if (attempt == null || !current()) return false;
      await offlineRuntime.refreshLocalCodes(isCurrent: current);
      if (!current() || !_hasGeneratedExactOfflineCodes(scope.owner)) {
        return false;
      }
      await _manualSetupStore.completeRecoveredManualSetup(pinned, attempt);
      return current();
    } catch (_) {
      return false;
    }
  }

  Future<void> _pullOfflineCodes() async {
    final scope = workspace.scope,
        fence = NativeAdmissionSessionFence(controller);
    if (_pulling ||
        workspace.uploadOnly ||
        scope == null ||
        _manualSetup != null) {
      return;
    }
    _pulling = true;
    try {
      bool current() =>
          mounted &&
          _manualSetup == null &&
          fence.current &&
          !workspace.uploadOnly &&
          identical(scope, workspace.scope);
      if (!current() ||
          !await _currentOfflineOwner(scope.owner) ||
          !current()) {
        return;
      }
      if (!await _passiveOfflineSetupAllowed(scope.owner) &&
          !await _recoverAbandonedSetupAfterPublication(scope, current)) {
        return;
      }
      if (!current()) return;
      await offlinePull.sync(
        SeedSyncScope(
          owner: scope.owner,
          installId: scope.install,
          epoch: scope.epoch,
          deviceId: controller.session?.deviceId,
        ),
      );
      if (fence.current && identical(scope, workspace.scope)) {
        await offlineRuntime.refreshLocalCodes();
      }
    } finally {
      _pulling = false;
    }
  }

  Future<NativeOfflineSetupResult> _runManualOfflineSetup(
    SeedSyncTransfer transfer,
  ) async {
    const unconfirmed = NativeOfflineSetupResult.unconfirmed;
    final owner = _onlineOwner, device = controller.session?.deviceId;
    if (owner == null ||
        device == null ||
        offlineEnrollment.owner != owner ||
        _manualSetup != null ||
        _pulling ||
        _admissionQueue.busy) {
      return unconfirmed;
    }
    final lock = localLock.lockGeneration;
    final session = NativeAdmissionSessionFence(controller);
    bool requested() =>
        mounted &&
        !transfer.cancelled &&
        !_signingOut &&
        identical(_manualSetup, transfer) &&
        session.current &&
        _onlineOwner == owner &&
        offlineEnrollment.owner == owner &&
        localLock.ready &&
        !localLock.locked &&
        localLock.lockGeneration == lock;
    NativeWorkspaceScope? pinned;
    bool currentPull() =>
        requested() &&
        localLock.foreground &&
        !workspace.uploadOnly &&
        pinned != null &&
        identical(pinned, workspace.scope);
    _manualSetup = transfer;
    try {
      if (!requested() || !localLock.foreground) return unconfirmed;
      final random = Random.secure();
      final attempt = List.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      await _manualSetupStore.beginManualSetup(owner, attempt);
      if (!requested()) return unconfirmed;
      await offlineEnrollment.setUp(stillRequested: requested);
      if (!requested() ||
          !offlineEnrollment.confirmed ||
          !offlineEnrollment.enabled ||
          offlineEnrollment.eraseUnknown) {
        return unconfirmed;
      }
      await _admitWorkspace(manualSetup: transfer);
      final scope = workspace.scope;
      if (scope == null || scope.owner != owner) return unconfirmed;
      pinned = scope;
      if (!currentPull()) return unconfirmed;
      transfer.bindLifetime(currentPull, manualAttempt: attempt);
      final result = await offlinePull.sync(
        SeedSyncScope(
          owner: owner,
          installId: scope.install,
          epoch: scope.epoch,
          deviceId: device,
        ),
        transfer: transfer,
      );
      if (result.outcome == SeedSyncOutcome.cancelled) {
        return NativeOfflineSetupResult.cancelled;
      }
      if (!currentPull()) return unconfirmed;
      if (result.outcome == SeedSyncOutcome.atomicTransferTooLarge) {
        return NativeOfflineSetupResult.tooLarge;
      }
      // The durable confirmation for an empty account is written by the
      // enrollment, while the owner projection that proves it is bound by its
      // own asynchronous read. Wait for that existing read instead of calling
      // a finished setup unconfirmed, and stay closed when it never arrives,
      // goes stale or is superseded. Every verification term is unchanged.
      if (result.exactlyEmpty &&
          await OfflineSetupBinding(
            verified: () => _canVerifyEmptySetup(owner),
            observe: () =>
                _readBoundOfflineAuthority(scope, stillCurrent: currentPull),
            current: currentPull,
          ).settle()) {
        transfer.finishSetupPreferences();
        await _manualSetupStore.completeEmptyManualSetup(
          _setupNativeScope(scope, device),
          attempt,
        );
        return currentPull() && _canVerifyEmptySetup(owner)
            ? NativeOfflineSetupResult.emptyEnabled
            : unconfirmed;
      }
      if (result.outcome != SeedSyncOutcome.synced) return unconfirmed;
      await offlineRuntime.refreshLocalCodes(isCurrent: currentPull);
      if (!currentPull() || !_hasGeneratedExactOfflineCodes(owner)) {
        return unconfirmed;
      }
      transfer.finishSetupPreferences();
      await _manualSetupStore.completeManualSetup(owner, attempt);
      return currentPull() ? NativeOfflineSetupResult.ready : unconfirmed;
    } catch (_) {
      return unconfirmed;
    } finally {
      if (identical(_manualSetup, transfer)) _manualSetup = null;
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
        (!_usesProtectedLogoutFixture ||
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
    if (_manualSetup != null || !current() || !_admissionQueue.tryBegin()) {
      return;
    }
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
    if (offlineEnrollment.confirmed && _manualSetup == null) {
      if (!offlineEnrollment.busy &&
          (workspace.uploadOnly || workspace.scope == null)) {
        unawaited(_admitWorkspace());
      } else {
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
    // Allowlisted observation of the fixture's own successor step: booleans
    // only, no identifiers, no exception text. Silent in ordinary builds.
    void note(String stage, [Map<String, Object?> more = const {}]) {
      if (!_usesProtectedLogoutFixture) return;
      debugPrint(
        'SUCCESSOR_STEP ${jsonEncode({'stage': stage, 'automatic': automatic, ...more})}',
      );
    }

    note('entry');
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
    final prestaged = id == null ? false : await check(id, stage: false);
    note('prestage', {
      'session': id != null,
      'fresh_grant': controller.session?.hasFreshSeedGrant == true,
      'staged': prestaged,
    });
    if (id == null || !prestaged || !await current()) {
      note('abandoned');
      return null;
    }
    return () async {
      if (automatic && widget.holdFixtureGrantedSuccessorStage) {
        note('run', {'held': true});
        return false;
      }
      if (id != await verifiedSession()) {
        note('run', {'same_session': false});
        return false;
      }
      if ((await offlineEnrollment.custody.readOwnerState(owner)).epoch !=
          epoch) {
        note('run', {'same_session': true, 'same_epoch': false});
        return false;
      }
      if (!await current()) {
        note('run', {
          'same_session': true,
          'same_epoch': true,
          'current': false,
        });
        return false;
      }
      if (!await check(id, stage: true)) {
        note('run', {
          'same_session': true,
          'same_epoch': true,
          'current': true,
          'staged': false,
        });
        return false;
      }
      if (!await current()) {
        note('run', {
          'same_session': true,
          'same_epoch': true,
          'staged': true,
          'current_after': false,
        });
        return false;
      }
      final resumed = workspaceSync.resumeForExplicitLogoutSuccessor();
      note('run', {
        'same_session': true,
        'same_epoch': true,
        'staged': true,
        'current_after': true,
        'resumed': resumed,
      });
      return resumed;
    };
  }

  // A new process no longer has the sign-in grant. Only native checked
  // confirmation for this exact current registration can resume admission.
  Future<bool> _resumeConfirmedGrantLogoutSuccessor(
    String owner,
    bool Function() current,
  ) async {
    if (!_usesProtectedLogoutFixture ||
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

  String? _onlineOwner;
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

  // A device, the Settings switch, and the Codes page share this positive
  // proof. Enrollment, catalog metadata, and an older scope aren't enough.
  bool _hasGeneratedExactOfflineCodes(String owner) =>
      _hasLocalOfflineAuthority(owner) &&
      offlineEnrollment.owner == owner &&
      offlineEnrollment.confirmed &&
      offlineEnrollment.enabled &&
      !offlineEnrollment.eraseUnknown &&
      offlineRuntime.hasGeneratedOfflineCodes(owner);

  late final Listenable _offlineSettingChanges = Listenable.merge([
    controller,
    localLock,
    workspace,
    offlineRuntime,
    offlineEnrollment,
  ]);
  late final OfflineDeviceProof _offlineDeviceProof = (
    changes: _offlineSettingChanges,
    read: (owner, device) =>
        controller.session?.deviceId == device &&
        _hasGeneratedExactOfflineCodes(owner),
  );

  bool _canVerifyEmptySetup(String owner) =>
      _hasLocalOfflineAuthority(owner) &&
      offlineEnrollment.owner == owner &&
      offlineEnrollment.confirmed &&
      offlineEnrollment.enabled &&
      !offlineEnrollment.eraseUnknown &&
      offlineRuntime.hasNoManagedTotpEntries(owner);

  Map<String, Object> _setupNativeScope(
    NativeWorkspaceScope scope,
    String device,
  ) => {
    'owner': scope.owner,
    'install': scope.install,
    'device': device,
    'epoch': scope.epoch,
    'namespace': scope.namespace,
  };

  Future<bool?> _readOfflineSetting(String owner) async {
    final scope = workspace.scope, device = controller.session?.deviceId;
    if (_atomicOfflineSetup &&
        scope != null &&
        device != null &&
        _canVerifyEmptySetup(owner)) {
      final fence = NativeAdmissionSessionFence(controller),
          foreground = _foregroundLease();
      final snapshot = offlineRuntime.snapshot, lock = localLock.lockGeneration;
      try {
        final enabled = await _manualSetupStore.emptyManualSetupEnabled(
          _setupNativeScope(scope, device),
        );
        if (fence.current &&
            foreground() &&
            identical(workspace.scope, scope) &&
            identical(offlineRuntime.snapshot, snapshot) &&
            localLock.lockGeneration == lock &&
            controller.session?.deviceId == device &&
            _canVerifyEmptySetup(owner)) {
          return enabled ? true : null;
        }
      } catch (_) {
        /* Missing native proof is not an enabled preference. */
      }
      return null;
    }
    return _readCodesOfflineReadiness(owner);
  }

  Future<bool?> _readCodesOfflineReadiness(String owner) async {
    final scope = workspace.scope;
    final saved = offlineRuntime.snapshot;
    final identity = controller.identityEpoch, lock = localLock.lockGeneration;
    bool current() =>
        mounted &&
        !_signingOut &&
        scope != null &&
        scope.owner == owner &&
        identical(workspace.scope, scope) &&
        identical(offlineRuntime.snapshot, saved) &&
        controller.identityEpoch == identity &&
        localLock.lockGeneration == lock;
    if (!current()) return null;
    final catalog = await workspace.offlineReadiness(owner);
    if (!current()) return null;
    if (catalog == false) {
      // A fresh exact negative invalidates the generated proof in every
      // surface; neither older generation nor a future catalog row can
      // reassert readiness without successful local generation again.
      offlineRuntime.invalidateGeneratedOfflineCodes(owner, saved);
      return false;
    }
    // Transient unknown is not a revocation of matching generation proof.
    return _hasGeneratedExactOfflineCodes(owner) ? true : null;
  }

  NativeWorkspaceScope? _boundOffScope;
  ({NativeWorkspaceScope scope, Object ticket})? _pendingOffCheck;
  bool _signingOut = false;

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
      final hold = widget.holdFixtureBindingRead;
      if (hold != null) await Future<void>.delayed(hold);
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
      if (widget.holdFixtureBindingRead != null) {
        debugPrint('BINDING_READ ${jsonEncode({'bound': true})}');
      }
      offlineEnrollment.bindOwner(scope.owner);
      if (mounted) setState(() {});
      await offlineEnrollment.refresh();
    } catch (_) {
      // Legacy, corrupt, inaccessible or mismatched binding is display-only.
      if (widget.holdFixtureBindingRead != null) {
        debugPrint('BINDING_READ ${jsonEncode({'bound': false})}');
      }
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

  Future<void> _admitWorkspace({
    bool retryIfBusy = false,
    SeedSyncTransfer? manualSetup,
  }) async {
    if (!identical(_manualSetup, manualSetup) ||
        manualSetup?.cancelled == true ||
        !mounted ||
        !_importForeground ||
        _signingOut ||
        (_usesProtectedLogoutFixture &&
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
        identical(_manualSetup, manualSetup) &&
        manualSetup?.cancelled != true &&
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
                sameGrant() &&
                await _passiveOfflineSetupAllowed(owner) &&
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
              if (_usesProtectedLogoutFixture && scope == null) {
                final eligible = await _protectedCleanup
                    .canStartExplicitSuccessor(owner, id);
                if (!authenticated()) return;
                final next = eligible
                    ? (owner: owner, identity: identity)
                    : null;
                if (next != _eligibleLogoutSuccessor) {
                  setState(() => _eligibleLogoutSuccessor = next);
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
        if (authenticated() && manualSetup == null) {
          unawaited(_pullOfflineCodes());
        }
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

  bool _protectedBootSettled = false;
  bool _protectedLogoutRunning = false;
  LogoutWorkspace? _lastProtectedConfirmation;
  ({NativeWorkspaceScope target, int generation})? _protectedLogoutWriter;
  bool _protectedWriterClosed = false;
  late final NativeLogoutRecovery _protectedLogout;
  late final AndroidLogoutRecoveryCleanup _protectedCleanup;
  static const _logoutCell = AndroidProtectedLogoutJournalCell();

  void _configureProtectedLogout() {
    _protectedCleanup = AndroidLogoutRecoveryCleanup(
      closeOldWriter: (old) async {
        if (old != _lastProtectedConfirmation ||
            widget.holdFixtureWriterClose) {
          return false;
        }
        if (_protectedWriterClosed) return true;
        final writer = _protectedLogoutWriter;
        if (writer == null) {
          // No Dart mount can start before this cold startup gate settles.
          if (_protectedBootSettled ||
              workspace.scope != null ||
              !await _protectedCleanup.coldWriterAbsent(old)) {
            return false;
          }
          _protectedWriterClosed = true;
          return true;
        }
        final done = await workspace.closeConfirmedLogoutWriter(
          writer,
          // The native worker has already read back the durable named deny.
          verifyProtectedDenial: () async => old == _lastProtectedConfirmation,
          drainExactWriters: () =>
              workspaceSync.suspendAndDrainForConfirmedLogout(
                timeout: const Duration(seconds: 8),
              ),
        );
        if (done) _protectedWriterClosed = true;
        return done;
      },
    );
    _protectedLogout = NativeLogoutRecovery(
      journal: const ProtectedNativeLogoutJournal(_logoutCell),
      cleanup: _protectedCleanup,
      sendExact: (old, request) =>
          controller.auth.replaySignedLogout(old.device, request),
      onConfirmed: (old) {
        if (controller.session != null &&
            controller.session?.deviceId != old.device) {
          return;
        }
        _lastProtectedConfirmation = old;
        _signingOut = true;
        offlineRuntime.suspendNativeAdmission(old.owner, old.epoch, true);
        controller.acceptProtectedLogout(old.device, cleanupPending: true);
      },
    );
    bridge.protectedSignOut = _protectedSettingsSignOut;
  }

  Future<void> _resumeProtectedLogout() async {
    if (!_usesProtectedLogoutFixture || _protectedLogoutRunning) return;
    _protectedLogoutRunning = true;
    try {
      final result = await _protectedLogout.resume();
      final prior = _lastProtectedConfirmation;
      if (result == NativeLogoutRecoveryResult.complete && prior != null) {
        controller.acceptProtectedLogout(prior.device, cleanupPending: false);
        _signingOut = false;
      }
      controller.reportProtectedJournalUnreadable(
        result == NativeLogoutRecoveryResult.unavailable && prior == null,
      );
      if (!controller.protectedLogoutBlocking && !_protectedBootSettled) {
        try {
          if (!await _protectedCleanup.beginWorkspaceAccess()) {
            controller.reportProtectedJournalUnreadable(true);
          }
        } catch (_) {
          controller.reportProtectedJournalUnreadable(true);
        }
      }
    } finally {
      _protectedLogoutRunning = false;
      if (!controller.protectedLogoutBlocking) _protectedBootSettled = true;
    }
  }

  Future<ScopedSignOutResult> _protectedSettingsSignOut() async {
    void marker(String step) {
      if (widget.fixtureSeedPasskey != null) debugPrint('LOGOUT_FIXTURE $step');
    }

    marker('Settings sign-out callback entered');
    if (_protectedLogoutRunning) {
      marker('Settings sign-out unavailable: another recovery is active');
      return ScopedSignOutResult.unconfirmed;
    }
    final session = controller.session;
    final scope = workspace.scope;
    if (session == null || scope == null || scope.owner != _onlineOwner) {
      marker(
        'Settings sign-out unavailable: no exact mounted owner and session',
      );
      return ScopedSignOutResult.unconfirmed;
    }
    _protectedLogoutRunning = true;
    try {
      marker('Reading protected sign-out journal');
      final stored = await const ProtectedNativeLogoutJournal(_logoutCell)
          .read();
      if (stored != null &&
          stored.workspace !=
              await _logoutCell.capture(scope, session.deviceId)) {
        return ScopedSignOutResult.unconfirmed;
      }
      marker('Capturing the exact signed operation');
      final prepared =
          stored ??
          await prepareAndroidLogoutJournalEntry(
            auth: controller.auth,
            cell: _logoutCell,
            scope: scope,
            expectedDevice: session.deviceId,
            currentFingerprint:
                AndroidKeystoreAdapter().readLogoutCredentialFingerprint,
          );
      if (!identical(workspace.scope, scope) ||
          controller.session?.deviceId != session.deviceId) {
        return ScopedSignOutResult.unconfirmed;
      }
      _protectedLogoutWriter = workspace.captureLogoutWriter(
        prepared.workspace,
      );
      _protectedWriterClosed = false;
      if (_protectedLogoutWriter == null) {
        return ScopedSignOutResult.unconfirmed;
      }
      marker('Submitting the captured signed operation');
      final outcome = stored == null
          ? await _protectedLogout.begin(prepared)
          : await _protectedLogout.resume();
      final confirmed = _lastProtectedConfirmation == prepared.workspace;
      if (!confirmed) return ScopedSignOutResult.unconfirmed;
      if (outcome == NativeLogoutRecoveryResult.complete) {
        controller.acceptProtectedLogout(
          session.deviceId,
          cleanupPending: false,
        );
        _signingOut = false;
        return ScopedSignOutResult.complete;
      }
      return ScopedSignOutResult.confirmedCleanupPending;
    } catch (e) {
      marker('Protected Settings sign-out stopped (${e.runtimeType})');
      return _lastProtectedConfirmation?.device == session.deviceId
          ? ScopedSignOutResult.confirmedCleanupPending
          : ScopedSignOutResult.unconfirmed;
    } finally {
      _protectedLogoutRunning = false;
    }
  }

  Future<void> _signOut() async {
    if (_signingOut) return;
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
      _androidReadWorkspaceChrome.overrideWithValue(_readWorkspaceChrome),
    ],
  );

  _AndroidWorkspaceChrome _readWorkspaceChrome() => (
    canSetUpOffline:
        controller.phase == NativeSessionPhase.signedIn &&
        _onlineOwner != null &&
        !workspace.offlineView &&
        !(offlineEnrollment.confirmed &&
            offlineRuntime.hasGeneratedOfflineCodes(_onlineOwner!) &&
            !_hasLocalOfflineAuthority(_onlineOwner!)) &&
        (offlineEnrollment.enabled ||
            (_eligibleLogoutSuccessor?.identity == controller.identityEpoch &&
                _eligibleLogoutSuccessor?.owner == _onlineOwner) ||
            (workspace.uploadOnly && offlineRuntime.snapshot != null)) &&
        !_signingOut,
    canDisableOffline: _boundOffScope != null,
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
  bool _admissionWasUnlocked = false;
  void _lockChanged() {
    final unlocked = localLock.ready && !localLock.locked;
    final justUnlocked = unlocked && !_admissionWasUnlocked;
    _admissionWasUnlocked = unlocked;
    navigationHistory.blocked = !unlocked;
    if (_workspaceInitialized &&
        (!_usesProtectedLogoutFixture ||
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
    final statusNative = SeedStatusChannel(seedChannel);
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
      prepareExplicitLogoutSuccessor: _usesProtectedLogoutFixture
          ? (owner, epoch) =>
                _prepareLogoutSuccessor(owner, epoch, automatic: false)
          : null,
      prepareGrantedLogoutSuccessor: _usesProtectedLogoutFixture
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
      api: SeedSyncHttp(
        post: bridge.seedPullPost,
        atomicBatchProfile: _atomicOfflineSetup,
      ),
      native: _atomicOfflineSetup
          ? SeedSyncAtomicNativeAdapter(seedNative)
          : SeedSyncNativeAdapter(seedNative),
      custody: AndroidSeedCustody(),
      current: _currentOfflineOwner,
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
    // A fresh process may first open offline. This retry is native-only;
    // it does not need an account session or enlarge a recorded erase.
    if (!_usesProtectedLogoutFixture) {
      unawaited(statusNative.retryPending().catchError((Object _) {}));
    }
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
    if (_usesProtectedLogoutFixture) _configureProtectedLogout();
    Future.wait([
      widget.google.probe(),
      passkeys.probe(),
      if (_usesProtectedLogoutFixture) _resumeProtectedLogout(),
    ]).whenComplete(() {
      if (mounted) {
        if (_usesProtectedLogoutFixture &&
            !controller.protectedLogoutBlocking) {
          unawaited(statusNative.retryPending().catchError((Object _) {}));
          _lockChanged();
        }
        _rootPresentation.read(_androidBootReady.notifier).reveal();
        setState(() {});
      }
    });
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
      if (_usesProtectedLogoutFixture && _lastProtectedConfirmation != null) {
        unawaited(_resumeProtectedLogout());
      }
      bridge.realtimeSetForeground(true);
      if (!_usesProtectedLogoutFixture ||
          (_protectedBootSettled && !controller.protectedLogoutBlocking)) {
        unawaited(offlineStatus.checkAll());
      }
      // The lock widget receives the same lifecycle event. Read its current
      // foreground/lock state after that observer has had its turn, instead
      // of mistaking an inactive shade for a new locked workspace.
      final foreground = _foregroundLease();
      scheduleMicrotask(() {
        if (!foreground()) return;
        if (_usesProtectedLogoutFixture &&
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
    _rootPresentation.dispose();
    _qualificationHttp?.close();
    WidgetsBinding.instance.removeObserver(this);
    controller.removeListener(_maybeRecover);
    if (controller.prepareColdRenewalView == _prepareColdRenewalDisplay) {
      controller.prepareColdRenewalView = null;
    }
    _preparedColdDisplay = null;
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
  Widget build(BuildContext context) =>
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
          hasLocalView: () => workspace.hasLocalView,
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
              // Workspace proof can change without replacing this native
              // route. Re-read the display projection in the current frame;
              // mutations below still validate against live native authority.
              _rootPresentation.invalidate(_androidWorkspaceChrome);
              final chrome = _rootPresentation.read(_androidWorkspaceChrome);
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
                offlineReadiness: _readCodesOfflineReadiness,
                offlineDeviceProof: _offlineDeviceProof,
                organizationRollbacks: _organizationRollbacks,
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
                  canSetUp: chrome.canSetUpOffline,
                  canDisable: chrome.canDisableOffline,
                  captureDisable: _captureOfflineDisable,
                  readiness: _readOfflineSetting,
                  runOfflineSetup: _atomicOfflineSetup
                      ? _runManualOfflineSetup
                      : null,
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
