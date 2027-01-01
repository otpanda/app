import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'account_security/host_presentation.dart';
import 'account_security/organization_store_presentation.dart';
import 'account_security/offline_readiness_frame.dart';
import 'account_security/organization_frame.dart';
import 'account_security/listenable_projection.dart';
import 'account_security/settings_presentation.dart';
import 'account_security/profile_presentation.dart';
import 'account_security/workspace_presentation.dart';
import 'codes_frequency.dart';
import 'codes/workspace_presentation.dart';
import 'local_codes_display.dart';
import 'otp_error_message.dart';
import 'otp_error.dart';
import 'otp_notice.dart';
import 'native/native_contacts.dart';

import 'package:flutter/foundation.dart'
    show
        Listenable,
        ValueNotifier,
        kIsWeb,
        setEquals,
        defaultTargetPlatform,
        TargetPlatform;

import 'transfer/export_catalogue.dart';
import 'transfer/export_selection_page.dart';
import 'transfer/export_transport.dart';
import 'transfer/sealed_export_source.dart';

import 'dart:math';

import 'transfer/browser_import_adapters.dart';
import 'transfer/owner_bound_import_coordinator.dart';
import 'transfer/verified_import_flow.dart';
import 'sharing_transport.dart';
import 'management_contract.dart' show MutationUnconfirmed;
import 'sharing_contract.dart';
import 'sharing_page.dart';
import 'sharing_accept_page.dart';
import 'transfer/import_review.dart';
import 'branding.dart';
import 'display_settings.dart';
import 'source_settings.dart';
import 'tile_display_preference.dart';
import 'tile_display_store.dart';
import 'about_page.dart';
import 'recently_deleted.dart';
import 'auth_entry.dart';
import 'phone_signin_requester_page.dart';
import 'product_shell.dart';
import 'detail_routes.dart';
import 'totp_batch_contract.dart';
import 'read_workspace_controller.dart';
import 'main.dart' show ClientHome;

import 'dart:async';
import 'dart:convert';

import 'assignment_dialog.dart';

import 'organization_contract.dart';

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'app_theme.dart';
import 'google_g.dart';

import 'browser_session.dart';
import 'browser_session_contract.dart';
import 'extension_connect.dart';
import 'desktop_connect.dart';
import 'extension_popup.dart';
import 'google_link.dart';
import 'lost_access_page.dart';
import 'recovery_contract.dart';
import 'native/offline_setup_progress.dart';
import 'recovery_panel.dart';
import 'profile_cache.dart';
import 'session_contract.dart';
import 'main_page_batch.dart';
import 'settings_hub.dart';
import 'offline_gate.dart';

// Each confirmation samples the current count once, without keeping a second
// mutable copy or changing what the user has already been asked to accept.
final _signOutWarningCount = Provider.autoDispose
    .family<int, (BrowserSessionBridge, Object)>((ref, request) {
      final bridge = request.$1;
      return bridge is UnsyncedWorkBridge
          ? (bridge as UnsyncedWorkBridge).unsyncedCount
          : 0;
    });

// One static, state-neutral description: it never loads, so it is never
// skeletonized and never reserves height for a longer variant. Only the
// toggle state itself loads.
const _verificationCopy =
    'New devices need a passkey or number match on another eligible signed-in device. Remembered devices skip this extra check.';

/// The read-back kept being overtaken by newer changes and hit its cap.
class _SecurityUnconfirmed implements Exception {
  const _SecurityUnconfirmed();
}

class _ReadTransport implements SessionTransport {
  final BrowserSessionBridge bridge;
  const _ReadTransport(this.bridge);
  @override
  Future<SessionResponse> getManagement(String path) => bridge.read(path);
  @override
  Future<void> close() async {}
}

/// An admitted device-local view, never an authenticated server document.
/// [preferWhenRestored] keeps pending work visible when transport returns.
/// [enqueue] is the only allowed save route for a draft from this view.
final class CachedOrganizationView {
  const CachedOrganizationView(
    this.body, {
    this.ownedEntryIds = const {},
    this.preferWhenRestored = false,
    this.enqueue,
  });

  final String body;
  final Set<String> ownedEntryIds;
  final bool preferWhenRestored;
  final Future<bool> Function(String draft)? enqueue;
}

/// Separate from fictional preview. Read-only data and browser signout only.
class BrowserAccountPage extends StatefulWidget {
  final BrowserSessionBridge? bridge;
  final bool loginEnabled;

  /// Whether paused Settings can offer a manual session restore.
  final bool showManualSettingsRestore;

  /// Separately expose sign-out for an already authenticated native host.
  /// Does not enable browser-only sign-in or account settings actions.
  final bool? signOutEnabled;
  final Future<SettingsDeviceSignOutTarget?> Function()?
  captureSettingsDeviceSignOut;
  final bool assignmentEnabled;
  final bool entryEditEnabled;
  final bool entryDomainsEnabled;
  final bool accountOnly;
  final bool workspaceEnabled;
  final int Function()? clock;
  final Widget? localSecuritySetting, pendingSignIns;
  final Widget? localDeviceUnlockSetting;
  final LocalCodesDisplay? localWorkspaceCodes;
  final TakeColdRenewalDisplay? takeColdRenewalDisplay;
  final bool Function()? mayRetainLocalDisplay;
  final FutureOr<CachedOrganizationView?> Function(String owner)?
  cachedOrganizationRead;
  final bool Function(String owner)? cachedOrganizationAllowed;
  final bool Function(String owner)? cachedOrganizationPresentationAllowed;
  final Listenable? cachedOrganizationChanges;

  /// Total queued pin/tag edits the server proved irreconcilable and that
  /// were rolled back locally. Increments when offline work is dropped.
  final ValueNotifier<int>? organizationRollbacks;

  /// Bumped when a sync pass could not read the offline queue back. Nothing is
  /// dropped in that case, so the wording must not say anything was.
  final ValueNotifier<int>? queueUnreadable;

  /// The offline workspace's scope and its count of entries dropped after a
  /// confirmed delete, read before each Codes refresh so a read that predates
  /// either is discarded.
  final ({int removals, String installId, int epoch})? Function()?
  captureWorkspaceStamp;

  /// Refetches the organization bootstrap alone, for a probe that says only the
  /// organization area moved (app#725). False when the refetch did not land.
  final Future<bool> Function()? refreshOrganization;

  /// Hands a fresh Codes read to the offline snapshot, so one realtime hint
  /// costs one read instead of two (app#725).
  final void Function(LiveWorkspaceRead read)? publishSnapshot;
  final ValueNotifier<({String owner, Object scope, String body})?>?
  reconciledOrganization;
  final Listenable? organizationAdmissionChanges;
  final ({String owner, Object token})? Function()? organizationAdmission;

  /// Native Codes loads its last encrypted use order with its first entries.
  /// Null keeps non-native clients on their existing organization provider.
  final Future<CachedCodesFrequency?> Function(String owner)?
  initialCodesFrequency;

  /// Reports catalog readiness for the current owner's managed TOTP entries.
  /// False shows one clear offline-readiness card; null means no signal.
  final Future<bool?> Function(String owner)? offlineReadiness;

  /// The controller's setup progress. The Codes page shows it at the top while
  /// a setup runs, instead of telling the user their offline codes are not
  /// ready with no sign of the work in flight.
  final OfflineSetupProgressSource? offlineSetupProgress;

  /// Asks the controller to run an offline pull again. It must only ever reach
  /// the pull, never `enrollment.setUp`: the page may not re-enable offline
  /// codes or ask for a passkey on its own.
  ///
  /// The Codes page calls it instead of leaving a "not ready" notice on screen
  /// next to a server that says the device works offline: the two cannot both
  /// be right, and a fresh pull is what settles which one is.
  final VoidCallback? requestOfflinePull;

  /// Positive-only proof for the "Works offline" tag: real local generation
  /// for this device, never a catalog row or a server session flag.

  /// Fires when account state the recovery panel shows changed elsewhere on
  /// the page (for example offline setup completing from a setting above the
  /// devices list): the panel re-reads instead of keeping its first snapshot.
  final Listenable? statusRefreshListenable;

  /// Optional entry shown at the top of Settings > Devices (the native app's
  /// phone sign-in). Never a floating action.
  final Widget? phoneSignIn;
  final SharingClient? sharingClient;
  final Object? sharingIdentity;
  final Widget? transferPage;
  final Widget Function(
    Set<(String?, String)> existing,
    Future<void> Function() refresh,
  )?
  transferPageBuilder;
  final ImportSaver? importSaver;
  final ValueChanged<ReadWorkspaceController>? onWorkspaceReady;
  final ValueChanged<ReadWorkspaceController>? onWorkspaceClosed;

  /// Unified codes or an allowed settings/recovery route. Unknown routes go home.
  final String? navigation;

  /// Called with a route id when the person navigates inside the page. It is
  /// never called for a change that came from [navigation].
  final ValueChanged<String>? onNavigate;
  const BrowserAccountPage({
    super.key,
    this.bridge,
    this.loginEnabled = false,
    this.showManualSettingsRestore = true,
    this.signOutEnabled,
    this.captureSettingsDeviceSignOut,
    this.assignmentEnabled = false,
    this.entryEditEnabled = false,
    this.entryDomainsEnabled = false,
    this.accountOnly = false,
    this.workspaceEnabled = false,
    this.clock,
    this.localSecuritySetting,
    this.localDeviceUnlockSetting,
    this.localWorkspaceCodes,
    this.takeColdRenewalDisplay,
    this.mayRetainLocalDisplay,
    this.cachedOrganizationRead,
    this.cachedOrganizationAllowed,
    this.cachedOrganizationPresentationAllowed,
    this.cachedOrganizationChanges,
    this.organizationRollbacks,
    this.queueUnreadable,
    this.captureWorkspaceStamp,
    this.refreshOrganization,
    this.publishSnapshot,
    this.reconciledOrganization,
    this.organizationAdmissionChanges,
    this.organizationAdmission,
    this.offlineReadiness,
    this.offlineSetupProgress,
    this.requestOfflinePull,
    this.initialCodesFrequency,
    this.pendingSignIns,
    this.statusRefreshListenable,
    this.phoneSignIn,
    this.sharingClient,
    this.sharingIdentity,
    this.transferPage,
    this.transferPageBuilder,
    this.importSaver,
    this.onWorkspaceReady,
    this.onWorkspaceClosed,
    this.navigation,
    this.onNavigate,
  });
  @override
  State<BrowserAccountPage> createState() => _BrowserAccountPageState();
}

class _BrowserAccountPageState extends State<BrowserAccountPage>
    with WidgetsBindingObserver {
  late final BrowserSessionBridge bridge;
  late final CodeStore store;
  late final ReadWorkspaceController workspace;
  SharingClient? get sharingClient {
    if (widget.sharingClient != null) return widget.sharingClient;
    if (bridge is! SharingManagementBridge) {
      return null;
    }
    final host = bridge as SharingManagementBridge;
    if (!host.sharingAvailable || status != 'restored') return null;
    final epoch = host.sharingEpoch;
    return SharingClient(
      BoundSharingTransport(
        current: () async =>
            host.sharingAvailable &&
            host.sharingEpoch == epoch &&
            bridge.status == 'restored',
        send: (p, b) => host.sharingPost(p, b, epoch),
      ),
    );
  }

  Object get sharingIdentity =>
      widget.sharingIdentity ??
      (
        sessionOwner,
        sessionKey,
        bridge is SharingManagementBridge
            ? (bridge as SharingManagementBridge).sharingEpoch
            : null,
      );
  OwnerBoundImportCoordinator? _webImporter;
  Object? _webImportIdentity;
  OwnerBoundImportCoordinator? get webImporter {
    if (bridge is! BrowserImportBridge ||
        sessionOwner == null ||
        sessionKey == null ||
        status != 'restored') {
      return null;
    }
    final host = bridge as BrowserImportBridge;
    if (!host.importAvailable) return null;
    final epoch = host.importEpoch, owner = sessionOwner!, key = sessionKey!;
    final identity = (owner, key, epoch);
    if (_webImportIdentity != identity) {
      _webImportIdentity = identity;
      _webImporter = OwnerBoundImportCoordinator(
        deviceId: key,
        current: () async =>
            mounted &&
            status == 'restored' &&
            sessionOwner == owner &&
            sessionKey == key &&
            host.importAvailable &&
            host.importEpoch == epoch,
        readSession: () async {
          final r = await bridge.read('/v1/manage/session');
          return (status: r.status, body: r.body);
        },
        post: (path, body) => browserImportPost(host, epoch, path, body),
        journal: BrowserImportJournal(host),
        recover: (body) => browserImportPost(
          host,
          epoch,
          '/v1/manage/totp/batch-recover',
          body,
        ),
      );
    }
    return _webImporter;
  }

  Widget? get webExport {
    final importer = webImporter;
    if (importer == null) return null;
    final host = bridge as BrowserImportBridge, epoch = host.importEpoch;
    final owner = sessionOwner, key = sessionKey;
    final transport = PasskeyExportTransport(
      post: (p, b) => browserExportPost(host, epoch, p, b),
      passkeys: BrowserImportPasskeys(host, epoch),
      current: importer.current,
      identity: () async {
        if (!await importer.current()) return null;
        final r = await bridge.read('/v1/manage/session?view=cache-v1');
        if (!await importer.current() || r.status != 200) return null;
        final v = jsonDecode(r.body);
        if (v is! Map ||
            v['ownerId'] != owner ||
            v['sessionId'] != key ||
            v['sessionId'] is! String ||
            !sessionIdPattern.hasMatch(v['sessionId']) ||
            v['expiresAt'] is! int ||
            v['expiresAt'] <= now()) {
          return null;
        }
        return ExportIdentity.web(
          ownerId: v['ownerId'],
          sessionId: v['sessionId'],
        );
      },
    );
    return Scaffold(
      body: ExportSelectionPage(
        loadCandidates: () async {
          return loadExportCatalogue((body) async {
            final r = await browserExportPost(
              host,
              epoch,
              '/v1/manage/totp/export-list',
              body,
            );
            if (!await importer.current()) throw StateError('session');
            if (r.status != 200 || r.body == null) {
              throw StateError('Export list unavailable');
            }
            return r.body!;
          });
        },
        makeSource: (ids) => SealedSeedExportSource(transport, entryIds: ids),
        saveFile: (name, text) async {
          if (!await importer.current()) return false;
          return host.exportDownload(name, text, epoch);
        },
        newUuid: () {
          final r = Random.secure(),
              b = List.generate(16, (_) => r.nextInt(256));
          b[6] = (b[6] & 15) | 64;
          b[8] = (b[8] & 63) | 128;
          final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
          return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
        },
        savedText: 'Download started. Check your Downloads folder. The file contains plaintext keys. OTPanda cannot confirm whether you kept or deleted it.',
      ),
    );
  }

  Widget? webTransfer(
    Set<(String?, String)> existing,
    Future<void> Function() refresh,
  ) {
    final coordinator = webImporter;
    if (coordinator == null) return null;
    final host = bridge as BrowserImportBridge;
    return VerifiedImportFlow(
      key: ValueKey(_webImportIdentity),
      deviceId: coordinator.deviceId,
      current: coordinator.current,
      readSession: coordinator.readSession,
      post: coordinator.post,
      journal: coordinator.journal,
      coordinator: coordinator,
      exportPage: webExport,
      onInvite: bridge is SharingInviteBridge
          ? (token) async {
              (bridge as SharingInviteBridge).openInvite(token);
            }
          : null,
      existing: existing,
      onSaved: () async {
        workspace.refreshAfterMutation();
        await refresh();
      },
      readFile: host.importFile,
    );
  }

  AccountRouteView get _routeView => _settingsProviders.read(accountRoute);
  AccountRoute get _accountRoute =>
      _settingsProviders.read(accountRoute.notifier);
  bool get accountOpen => _routeView.open;
  set accountOpen(bool value) => _accountRoute.open(value);

  /// Generated codes survive a Settings round trip: the codes view is rebuilt
  /// on return, but this keeps the held codes it shows.
  final batchSlot = MainPageBatchSlot();
  SettingsCategory? get settingsCategory => _routeView.category;
  set settingsCategory(SettingsCategory? value) =>
      _accountRoute.category(value);
  bool get passkeysOpen => _routeView.passkeys;
  set passkeysOpen(bool value) => _accountRoute.passkeys(value);
  bool securityRequested = false;
  late final ProviderContainer _settingsProviders;
  ProviderSubscription<OfflineSetupState>? _setupSubscription;
  // Native owner or share scope can change during an ancestor's build. The
  // host reads these snapshots synchronously and schedules repaint without
  // making the Settings Consumer depend on a mid-build provider update.
  /// True once the page's provider container is gone. Late callbacks still
  /// arrive after dispose and must not read it.
  bool _scopeClosed = false;
  late final _scopeProviders = ProviderContainer(
    overrides: [
      accountIdentityPresentation.overrideWith(
        (ref) => (
          epoch: organizationEpoch,
          owner: sessionOwner,
          binding: _sessionBinding,
        ),
      ),
      accountOrganization.overrideWith(
        (ref) => (
          ready: organizationReady,
          busy: organizationBusy,
          tagWrite: tagWriteInFlight,
          tagCheck: tagCheckNeeded,
        ),
      ),
    ],
  );
  bool _hostFramePending = false;
  void _scheduleAccountFrame<T>(T? previous, T next) {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase !=
        SchedulerPhase.persistentCallbacks) {
      // A device readiness or session notification outside build must change
      // the very next frame, even when there is no other repaint pending.
      setState(() {});
      return;
    }
    if (_hostFramePending) return;
    _hostFramePending = true;
    // Parent inputs may also change during build. Never mark an unrelated
    // mounted view dirty inside that build; reads still see the latest state.
    scheduleMicrotask(() {
      _hostFramePending = false;
      if (mounted) setState(() {});
    });
  }

  void _watchAccountFrame() {
    _settingsProviders.listen(accountHostRouteState, _scheduleAccountFrame);
    _settingsProviders.listen(accountRoute, _scheduleAccountFrame);
    _settingsProviders.listen(settingsProfile, _scheduleAccountFrame);
    _settingsProviders.listen(accountOfflineReadiness, _scheduleAccountFrame);
    _scopeProviders.listen(accountOrganizationNotice, _scheduleAccountFrame);
  }

  SettingsSecurity get _settingsSecurity =>
      _settingsProviders.read(settingsSecurity.notifier);
  SettingsSecurityView get _securityView =>
      _settingsProviders.read(settingsSecurity);
  bool get securityLoading => _securityView.loading;
  bool get securityFailed => _securityView.failed;
  // Live updates for the security status: one shared-socket subscription while an
  // Account & security page is shown. A hint carries no data; it only asks for the
  // ordinary authenticated status read, coalesced to one in flight plus one trailing.
  void Function()? securityUnsubscribe;
  bool securityTrailing = false;
  Timer? securitySpacing;
  bool securityCooling = false;
  int securityTicks = 0;

  /// Selects what [id] names without telling the router. Unknown ids do
  /// nothing. [direct] sets state only, for use before the first load.
  void applyRoute(String? id, {bool direct = false}) {
    if (id == null) return;
    if (id != SettingsCategory.sharing.route) {
      _scopeProviders.invalidate(accountShareSelection);
    }
    if (settingsCategoryForRoute(id) != SettingsCategory.account ||
        id == settingsPasskeysRoute) {
      overviewPreparedRevision = null;
    }
    if (id == 'codes' || parseDetailRoute(id) != null) {
      if (!widget.workspaceEnabled) return;
      settingsCategory = null;
      passkeysOpen = false;
      if (accountOpen) {
        accountOpen = false;
        if (!direct) {
          workspace.resume();

          unawaited(workspace.refreshAfterReturn());
        }
      } else if (!direct) {}
      return;
    }
    if (!isSettingsRoute(id)) {
      applyRoute('codes', direct: direct);
      return;
    }
    passkeysOpen = id == settingsPasskeysRoute;
    settingsCategory = passkeysOpen
        ? SettingsCategory.account
        : settingsCategoryForRoute(id);
    if (!accountOpen && widget.workspaceEnabled) {
      accountOpen = true;
      if (!direct) {
        workspace.suspend(preserve: true);
        // The restored workspace already holds session/header identity.
        // Each category owns its reads when shown; the hub needs none.
      }
    }
  }

  @override
  void didUpdateWidget(BrowserAccountPage old) {
    super.didUpdateWidget(old);
    final readinessScopeChanged =
        !identical(
          old.organizationAdmissionChanges,
          widget.organizationAdmissionChanges,
        ) ||
        !identical(
          old.cachedOrganizationChanges,
          widget.cachedOrganizationChanges,
        ) ||
        (old.offlineReadiness == null) != (widget.offlineReadiness == null);
    if (!identical(
      old.organizationAdmissionChanges,
      widget.organizationAdmissionChanges,
    )) {
      old.organizationAdmissionChanges?.removeListener(
        _organizationAdmissionChanged,
      );
      old.organizationAdmissionChanges?.removeListener(
        _offlineReadinessChanged,
      );
      widget.organizationAdmissionChanges?.addListener(
        _organizationAdmissionChanged,
      );
      widget.organizationAdmissionChanges?.addListener(
        _offlineReadinessChanged,
      );
    }
    if (!identical(
      old.cachedOrganizationChanges,
      widget.cachedOrganizationChanges,
    )) {
      old.cachedOrganizationChanges?.removeListener(_updateCachedOrganization);
      old.cachedOrganizationChanges?.removeListener(_offlineReadinessChanged);
      old.organizationRollbacks?.removeListener(_organizationRollbacksChanged);
      old.queueUnreadable?.removeListener(_queueUnreadableChanged);
      widget.cachedOrganizationChanges?.addListener(_updateCachedOrganization);
      widget.cachedOrganizationChanges?.addListener(_offlineReadinessChanged);
      widget.organizationRollbacks?.addListener(_organizationRollbacksChanged);
      widget.queueUnreadable?.addListener(_queueUnreadableChanged);
    }
    if (readinessScopeChanged) _offlineReadinessChanged();
    if (!identical(old.reconciledOrganization, widget.reconciledOrganization)) {
      old.reconciledOrganization?.removeListener(_acceptReconciledOrganization);
      widget.reconciledOrganization?.addListener(_acceptReconciledOrganization);
    }
    if (old.sharingIdentity != widget.sharingIdentity) {
      // Retiring a scope resets the organization frame, and a widget life-cycle
      // may not write provider state, so the retirement runs once this frame is
      // built. Nothing renders the old scope in between: the identity the frame
      // shows is retired at the same moment, and the new read starts here.
      final priorEpoch = organizationEpoch;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || organizationEpoch != priorEpoch) return;
        retireOrganizationScope();
        final epoch = organizationEpoch;
        if (!mounted || epoch != organizationEpoch) return;
        _updateCachedOrganization();
        if (!organizationReady) unawaited(loadOrganizationSection());
      });
    }
    if (widget.navigation != null &&
        widget.navigation != old.navigation &&
        status == 'restored') {
      applyRoute(widget.navigation);
    }
  }

  void navigated(String id) => widget.onNavigate?.call(id);
  void openSettings() {
    overviewPreparedRevision = null;
    _accountRoute.show(open: true);
    workspace.suspend(preserve: true);
    navigated(settingsHubRoute);
  }

  void leaveSettings() {
    overviewPreparedRevision = null;
    workspace.resume();
    _accountRoute.show(open: false);
    navigated('codes');
    workspace.refreshAfterReturn();
  }

  AccountHostView get _hostView => _settingsProviders.read(accountHost);
  AccountHost get _accountHost => _settingsProviders.read(accountHost.notifier);
  bool get busy => _hostView.busy;
  set busy(bool value) => _accountHost.busy(value);
  String get status => _hostView.phase;
  set status(String value) => _accountHost.phase(value);
  int _messageRevision = 0;
  ({PinSaveIntent intent, int epoch, Object instance})? _pinFailure;
  String get message => _hostView.notice;
  set message(String value) {
    _accountHost.notice(value);
    _messageRevision++;
    // A replacement or dismissal retires the notice even if its text matches.
    _pinFailure = null;
  }

  bool get messageIsError => _hostView.error;
  set messageIsError(bool value) => _accountHost.error(value);
  int revision = 0;
  int? accountExpiresAt;
  SettingsProfile get _settingsProfile =>
      _settingsProviders.read(settingsProfile.notifier);
  AccountProfileView get _profileView =>
      _settingsProviders.read(settingsProfile);
  AccountOverview? get overview => _profileView.overview;
  set overview(AccountOverview? value) => _settingsProfile.overview(value);
  Map<String, dynamic>? get securityInfo => _securityView.status;

  // Display-only positions belong to the account host's scoped provider.
  bool? get lastExtraVerification => _securityView.verification?.enabled;
  String? get lastExtraVerificationOwner => _securityView.verification?.owner;
  String? get settingChange => _securityView.pendingChange;

  /// Static identity from this sign-in's cache (see ProfileCacheBridge). It only
  /// feeds the header; passkeys, Google status and the rest always come from the
  /// live overview.
  CachedProfile? get cachedProfile => _profileView.cached;
  set cachedProfile(CachedProfile? value) => _settingsProfile.cache(value);
  String? sessionOwner, sessionKey;
  int _sessionBinding = 0;
  AccountIdentityView get _identityView =>
      _scopeProviders.read(accountIdentityPresentation);
  void _setSessionIdentity(String? owner, String? key) {
    if (owner == sessionOwner && key == sessionKey) return;
    sessionOwner = owner;
    sessionKey = key;
    _sessionBinding++;
    if (mounted && !disposingOrganization) {
      _scopeProviders.invalidate(accountIdentityPresentation);
      _scheduleAccountFrame(null, 0);
    }
  }

  bool overviewAttempted = false;
  bool get overviewLoading => _profileView.loading;
  set overviewLoading(bool value) => _settingsProfile.loading(value);
  // A held overview may still display but must be marked as out of date.
  bool get overviewStale => _profileView.stale;
  set overviewStale(bool value) => _settingsProfile.stale(value);
  // When the held overview was read. The Account page appearing right after
  // that read (the open itself) does not read it a second time.
  DateTime? overviewFetchedAt;
  int overviewInFlightRevision = -1;
  int accountPagesShown = 0;
  int? overviewPreparedRevision;

  /// Stands in for the store once the page's container is gone, so a late
  /// callback reads an empty document instead of a disposed container.
  final OrganizationStore _closedOrganization = OrganizationStore();
  OrganizationStore get organization => _scopeClosed
      ? _closedOrganization
      : _scopeProviders.read(organizationStore);
  AccountOrganizationView get _organizationView =>
      _scopeProviders.read(accountOrganization);
  bool get organizationReady =>
      !_scopeClosed && _scopeProviders.read(organizationFrame).ready;
  bool get organizationBusy =>
      !_scopeClosed && _scopeProviders.read(organizationFrame).busy;
  void _updateOrganizationFrame({
    bool? ready,
    bool? busy,
    bool changed = false,
  }) {
    if (!mounted || disposingOrganization) return;
    // The frame is provider state now, so anything can watch it instead of
    // rebuilding the whole page to read two booleans (app#669).
    changed =
        _scopeProviders
            .read(organizationFrame.notifier)
            .frame(ready: ready, busy: busy) ||
        changed;
    if (!changed) return;
    _scopeProviders.invalidate(accountOrganization);
    _publishOrganizationAccess(organizationChanged: true);
  }

  set organizationReady(bool value) => _updateOrganizationFrame(ready: value);
  set organizationBusy(bool value) => _updateOrganizationFrame(busy: value);
  OrganizationStore? _offlineOrganization;

  int _cachedOrganizationReadVersion = 0;
  Future<bool> Function(String)? _enqueueCachedOrganization;
  bool _preferCachedOrganization = false;

  bool _canShowCachedOrganization(String owner) =>
      widget.cachedOrganizationAllowed?.call(owner) ?? true;

  OrganizationStore? get _visibleOfflineOrganization {
    final owner = workspace.store.ownerId;
    return owner != null && _canShowCachedOrganization(owner)
        ? _offlineOrganization
        : null;
  }

  bool _canPresentCachedOrganization(String owner) =>
      widget.cachedOrganizationPresentationAllowed?.call(owner) ??
      _canShowCachedOrganization(owner);

  OrganizationStore? get _displayOfflineOrganization {
    final owner = workspace.store.ownerId;
    return owner != null && _canPresentCachedOrganization(owner)
        ? _offlineOrganization
        : null;
  }

  AccountCachedOrganizationAccess? get _cachedOrganizationAccess {
    final owner = workspace.store.ownerId;
    final held = _offlineOrganization;
    if (owner == null || held == null) return null;
    return (
      mayPresent: _canPresentCachedOrganization(owner),
      mayEdit: _canShowCachedOrganization(owner),
    );
  }

  void _updateCachedOrganization() {
    _publishOrganizationAccess();
    final owner = workspace.store.ownerId;
    final source = widget.cachedOrganizationRead;
    final version = ++_cachedOrganizationReadVersion;
    final epoch = organizationEpoch;
    void show(CachedOrganizationView? view) {
      if (!mounted ||
          version != _cachedOrganizationReadVersion ||
          epoch != organizationEpoch ||
          owner != workspace.store.ownerId) {
        return;
      }
      // A read started before blur can complete after the foreground lease
      // is gone. Do not apply it or use the interruption to drop shown pins.
      if (owner != null &&
          workspace.hasLoaded &&
          workspace.signedIn &&
          !_canShowCachedOrganization(owner) &&
          _canPresentCachedOrganization(owner)) {
        if (_offlineOrganization != null) {
          _updateOrganizationFrame(changed: true);
        }
        return;
      }
      final prior = _offlineOrganization;
      final wasPreferred = _preferCachedOrganization;
      OrganizationStore? next;
      Future<bool> Function(String)? enqueue;
      if (owner != null && view != null && _canShowCachedOrganization(owner)) {
        try {
          final ids = workspace.store.entries.map((entry) => entry.id);
          final document = jsonDecode(view.body) as Map<String, dynamic>;
          final save = view.enqueue;
          if (save != null) {
            if (status == 'restored' && organizationReady) {
              // The device queue is scoped to owned entries. Preserve any
              // live-only entry preferences separately from that projection.
              final tags = _organizationTagIds(document);
              document['entries'] = [
                ...(document['entries'] as List),
                for (final row in organization.document()['entries'] as List)
                  if (!view.ownedEntryIds.contains(row['entryId']))
                    {
                      ...row as Map<String, dynamic>,
                      'tagIds': (row['tagIds'] as List)
                          .where(tags.contains)
                          .toList(),
                    },
              ];
            }
            enqueue = (body) async {
              final draft = (jsonDecode(body) as Map)['document'] as Map;
              // Do not claim an edit was saved if the offline writer would
              // silently omit a change to a live-only entry. Deleting a tag
              // globally is allowed to remove that tag from those rows too.
              final remainingTags = _organizationTagIds(draft);
              Map<String, (bool, String)> liveOnly(Map doc) => {
                for (final row in doc['entries'] as List)
                  if (!view.ownedEntryIds.contains(row['entryId']))
                    row['entryId'] as String: (
                      row['pinned'] as bool,
                      jsonEncode(
                        (row['tagIds'] as List)
                            .where(remainingTags.contains)
                            .cast<String>()
                            .toList()
                          ..sort(),
                      ),
                    ),
              };
              final before = liveOnly(document), after = liveOnly(draft);
              for (final id in {...before.keys, ...after.keys}) {
                const empty = (false, '[]');
                if ((before[id] ?? empty) != (after[id] ?? empty)) return false;
              }
              return save(body);
            };
          }
          next = OrganizationStore()..restore(document, ids);
          // A restored session can repeatedly observe the same projection.
          // Keep dialog identity when its document hasn't actually changed.
          if (prior != null &&
              prior.revision == next.revision &&
              jsonEncode(prior.document()) == jsonEncode(next.document())) {
            next = prior;
          }
        } catch (_) {
          // The persisted document is a fallback, not a grant for writes.
          next = null;
          enqueue = null;
        }
      }
      _offlineOrganization = next;
      _enqueueCachedOrganization = enqueue;
      _preferCachedOrganization =
          next != null && view?.preferWhenRestored == true;
      if (!identical(prior, next) ||
          wasPreferred != _preferCachedOrganization) {
        _updateOrganizationFrame(changed: true);
      }
    }

    if (owner == null ||
        source == null ||
        !workspace.hasLoaded ||
        !workspace.signedIn ||
        !_canShowCachedOrganization(owner)) {
      show(null);
      return;
    }
    try {
      final body = source(owner);
      if (body is Future<CachedOrganizationView?>) {
        unawaited(body.then(show, onError: (Object _) => show(null)));
      } else {
        show(body);
      }
    } catch (_) {
      show(null);
    }
  }

  Set<String> _organizationTagIds(Map document) => {
    for (final t in document['tags'] as List) t['id'] as String,
  };

  bool get _usesDeviceOrganization =>
      _preferCachedOrganization ||
      (status != 'restored' && widget.cachedOrganizationRead != null);

  /// Use the encrypted queue's projection while edits are pending, even
  /// after transport returns. Authenticated reads keep their own store.
  OrganizationStore? get _editingOrganization => _usesDeviceOrganization
      ? _visibleOfflineOrganization
      : organizationReady
      ? organization
      : _visibleOfflineOrganization;

  void _acceptReconciledOrganization() {
    final event = widget.reconciledOrganization?.value;
    final admission = widget.organizationAdmission?.call();
    if (!mounted ||
        event == null ||
        admission == null ||
        event.owner != tagOwner ||
        event.owner != admission.owner ||
        !identical(event.scope, admission.token)) {
      return;
    }
    try {
      final document = jsonDecode(event.body) as Map<String, dynamic>;
      if (organizationReady &&
          (document['revision'] as int) < organization.revision) {
        return;
      }
      _restoreOrganization(document);
    } catch (_) {
      // A malformed document must not replace the last usable copy.
    }
  }

  int _seenOrganizationRollbacks = 0;

  int _seenQueueUnreadable = 0;

  void _queueUnreadableChanged() {
    final total = widget.queueUnreadable?.value ?? 0;
    if (!mounted || total <= _seenQueueUnreadable) return;
    _seenQueueUnreadable = total;
    // A queue that cannot be read back is not a dropped change: the records are
    // still on this device and every pass retries them (app#719).
    messageIsError = true;
    message = 'Some changes made offline have not been sent yet: this device could not read its offline queue. Nothing was dropped, and the app will keep trying.';
  }

  void _organizationRollbacksChanged() {
    final total = widget.organizationRollbacks?.value ?? 0;
    if (!mounted || total <= _seenOrganizationRollbacks) return;
    _seenOrganizationRollbacks = total;
    // The rollback already rewrote the projection: show the current state
    // and warn that confirmed-lost offline edits were dropped.
    _updateCachedOrganization();
    messageIsError = true;
    // One surface for every offline change the server refused: a pin or tag
    // the server would not take, a queued delete it refused (the entry comes
    // back), or a restore it refused (the deletion stands). The wording stays
    // general because the rollback can be any of them.
    message = 'Some changes made offline could not be synced: the server refused them. What you see now is the current state.';
  }

  Object? _requestedOrganizationAdmission;
  bool _checkingOrganizationAdmission = false;

  // null: not yet evaluated (no card). true/false: last readiness answer.
  AccountOfflineReadinessView get _offlineReadiness =>
      _settingsProviders.read(accountOfflineReadiness);
  AccountOfflineReadiness get _offlineReadinessState =>
      _settingsProviders.read(accountOfflineReadiness.notifier);
  bool? get _offlineReady => _offlineReadiness.ready;
  String? get _offlineReadyOwner => _offlineReadiness.owner;
  int get _offlineReadyEpoch =>
      _scopeProviders.read(offlineReadinessFrame).epoch;
  int _bumpOfflineReadyEpoch() =>
      _scopeProviders.read(offlineReadinessFrame.notifier).bump();
  bool get _offlineReadyBusy =>
      _scopeProviders.read(offlineReadinessFrame).busy;
  set _offlineReadyBusy(bool value) =>
      _scopeProviders.read(offlineReadinessFrame.notifier).busy(value);
  bool _offlineReadinessForeground = true;

  /// One automatic setup request per mount; a setup that finds nothing to do
  /// must not loop.
  bool _offlinePullRequested = false;

  bool get _offlineCodesDefinitelyNotReady =>
      widget.offlineReadiness != null &&
      _offlineReadyOwner == workspace.store.ownerId &&
      _offlineReady == false;

  /// The top of the Codes page: live setup progress while a setup runs, and the
  /// readiness notice otherwise (removed with the local proof in the next
  /// change). The card is the same state the settings row and the dialog read.
  Widget? _offlineSetupCard() {
    final setup = widget.offlineSetupProgress == null
        ? offlineSetupIdle
        : _settingsProviders.read(offlineSetup);
    final running = switch (setup.phase) {
      OfflineSetupPhase.verifying ||
      OfflineSetupPhase.listing ||
      OfflineSetupPhase.downloading ||
      OfflineSetupPhase.saving ||
      OfflineSetupPhase.waiting => true,
      _ => false,
    };
    // Routine sync is silent. The card is for a setup that is putting the
    // codes on this device for the first time, and it says that in plain words:
    // no stages, no counts, no mention of servers. He asked for progress here
    // during the automatic first setup, not a running commentary on syncing.
    // Only a device that has been read and found without its codes gets the
    // card. An ordinary open on a set-up device pulls in the background and
    // shows nothing, and the moment before the first read is not a claim.
    if (running && _offlineCodesDefinitelyNotReady) {
      return const Padding(
        padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            OtpNotice(
              key: Key('offline-setup-card'),
              severity: OtpNoticeSeverity.info,
              message: 'Setting up offline codes on this device.',
              dismiss: OtpNoticeDismiss.persistent,
            ),
            SizedBox(height: 6),
            LinearProgressIndicator(
              key: Key('offline-setup-card-progress'),
              semanticsLabel: 'Offline setup progress',
            ),
          ],
        ),
      );
    }
    // A setup that failed says why, where the progress was, with a way to try
    // again: the row alone would just return to off and say nothing.
    if (setup.phase == OfflineSetupPhase.failed &&
        _offlineCodesDefinitelyNotReady) {
      final request = widget.requestOfflinePull;
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: OtpNotice(
          key: const Key('offline-setup-failed'),
          severity: OtpNoticeSeverity.warning,
          message:
              setup.message ??
              'Offline setup did not finish. Try again when connected.',
          dismiss: OtpNoticeDismiss.manual,
          actionLabel: request == null ? null : 'Try again',
          onAction: request == null
              ? null
              : () {
                  _offlinePullRequested = true;
                  request();
                },
        ),
      );
    }
    if (_offlineCodesDefinitelyNotReady) {
      // The server may still say this device works offline. Rather than show a
      // claim that can contradict it, ask for a setup: if the local set really
      // is incomplete the pull fills it, and the card above shows the progress.
      final request = widget.requestOfflinePull;
      if (request != null && !_offlinePullRequested) {
        _offlinePullRequested = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) request();
        });
        return null;
      }
      // Only a setup that ran to the end and still left this device without
      // readable codes is a problem the user can act on. Anything else - no
      // setup yet, offline codes deliberately off, a repair still to come - is
      // ours to fix quietly, and a message there would be a claim he cannot do
      // anything about.
      // With a setup source the app repairs this itself, so the message waits
      // for a setup that ran to the end and still left the set unreadable.
      // Without one there is nothing automatic to wait for, and the user is the
      // only one who can act.
      if (widget.offlineSetupProgress != null &&
          setup.phase != OfflineSetupPhase.on) {
        return null;
      }
      return const Padding(
        padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: OtpNotice(
          key: Key('offline-not-ready'),
          severity: OtpNoticeSeverity.info,
          message: "Offline codes aren't ready on this device.",
          dismiss: OtpNoticeDismiss.persistent,
        ),
      );
    }
    return null;
  }

  void _offlineReadinessChanged() {
    if (!mounted || _scopeClosed) return;
    // The workspace controller notifies synchronously, sometimes during a
    // build. This work only starts a background readiness read, so it waits for
    // the frame to be built; the row's own update stays where it is (app#669).
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (mounted) _offlineReadinessChanged();
      });
      return;
    }
    _bumpOfflineReadyEpoch();
    if (_offlineReady == false) {
      _offlineReadinessState.clear();
    }
    _readOfflineReadiness();
  }

  void _readOfflineReadiness() {
    final read = widget.offlineReadiness;
    final owner = workspace.store.ownerId;
    if (read == null || owner == null || !_offlineReadinessForeground) {
      if (_offlineReady != null) {
        _offlineReadinessState.clear();
      }
      return;
    }
    if (_offlineReadyBusy) return;
    _offlineReadyBusy = true;
    final epoch = _offlineReadyEpoch;
    unawaited(
      Future.sync(() => read(owner))
          .then((ready) {
            if (mounted &&
                epoch == _offlineReadyEpoch &&
                workspace.store.ownerId == owner &&
                (ready != _offlineReady || owner != _offlineReadyOwner)) {
              _offlineReadinessState.update(owner, ready);
            }
          })
          .catchError((Object _) {})
          .whenComplete(() {
            _offlineReadyBusy = false;
            // Coalesce a state change that arrived during this catalog read.
            // Nothing runs again unless one of the existing signals changed.
            if (mounted && epoch != _offlineReadyEpoch) {
              _readOfflineReadiness();
            }
          }),
    );
  }

  bool _organizationNoticePending = false;
  bool _organizationViewChanged = false;

  void _publishOrganizationAccess({bool organizationChanged = false}) {
    if (!mounted || disposingOrganization) return;
    _organizationViewChanged |= organizationChanged;
    if (_organizationNoticePending) return;
    void publish() {
      _organizationNoticePending = false;
      if (!mounted || disposingOrganization) return;
      final changed = _organizationViewChanged;
      _organizationViewChanged = false;
      final notice = _scopeProviders.read(accountOrganizationNotice.notifier);
      final access = _cachedOrganizationAccess;
      if (changed) {
        notice.changed(access);
      } else {
        notice.admission(access);
      }
    }

    // didUpdateWidget and sibling builds can retire or admit a scope. Live
    // reads still see the new scope immediately; only the notice must wait.
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      _organizationNoticePending = true;
      scheduleMicrotask(publish);
    } else {
      publish();
    }
  }

  void _organizationAdmissionChanged() {
    if (!mounted || disposingOrganization) return;
    _publishOrganizationAccess();
    if (status != 'restored' && widget.cachedOrganizationRead != null) {
      _updateCachedOrganization();
      return;
    }
    if (_checkingOrganizationAdmission ||
        organizationBusy ||
        status != 'restored' ||
        bridge.status != 'restored') {
      return;
    }
    final expected = widget.organizationAdmission?.call();
    if (expected == null ||
        expected.owner != workspace.store.ownerId ||
        identical(expected.token, _requestedOrganizationAdmission)) {
      return;
    }
    _checkingOrganizationAdmission = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkingOrganizationAdmission = false;
      if (!mounted ||
          organizationBusy ||
          status != 'restored' ||
          bridge.status != 'restored') {
        return;
      }
      final current = widget.organizationAdmission?.call();
      if (current == null ||
          current.owner != workspace.store.ownerId ||
          identical(current.token, _requestedOrganizationAdmission)) {
        return;
      }
      // Never keep a pre-admission response as the cache seed.
      unawaited(loadOrganizationSection());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  int organizationEpoch = 0, organizationSnapshot = 0, organizationRequest = 0;
  final tagDialogEpoch = ValueNotifier(0);
  bool disposingOrganization = false;
  // Account-scoped in-memory state outlives the dialog and any pending write.
  // A check started before the write failed cannot clear its later marker.
  final tagWritesInFlight = <String>{};
  final tagChecksNeeded = <String, ({int submittedRevision})>{};
  String? get tagOwner => workspace.store.ownerId ?? sessionOwner;
  bool get tagCheckNeeded => tagChecksNeeded.containsKey(tagOwner);
  bool get tagWriteInFlight => tagWritesInFlight.contains(tagOwner);

  void retireOrganizationScope() {
    if (_scopeClosed) return;
    organizationEpoch++;
    organizationRequest++;
    if (!disposingOrganization) {
      _scopeProviders.invalidate(accountIdentityPresentation);
    }
    // Native identity can change while an ancestor is building. Dialogs live
    // in the overlay, so mark them dirty after that build, not inside it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !disposingOrganization) {
        tagDialogEpoch.value = organizationEpoch;
      }
    });
    organization.clear();
    if (!_scopeClosed) {
      _scopeProviders.read(organizationStore.notifier).reset();
    }
    _offlineOrganization = null;
    _enqueueCachedOrganization = null;
    _preferCachedOrganization = false;
    _requestedOrganizationAdmission = null;
    _updateOrganizationFrame(ready: false, busy: false, changed: true);
    if (!disposingOrganization) {
      _scopeProviders.invalidate(accountShareSelection);
    }
  }

  bool maintaining = false;
  Future<void> maintainSession() async {
    if (maintaining ||
        busy ||
        bridge is! SessionContinuityBridge ||
        !['restored', 'session-paused', 'restoring'].contains(status)) {
      return;
    }
    maintaining = true;
    try {
      await (bridge as SessionContinuityBridge).maintain();
      if (!mounted) return;
      if (bridge.status == 'sign-in-required') {
        workspace.clear();
        store.clear();
        clearOrganization();
        status = 'sign-in-required';
        return;
      }
      final expiry = (bridge as SessionContinuityBridge).accessExpiresAt;
      store.updateSessionExpiry(expiry, now());
      if (accountExpiresAt != null && expiry > now()) accountExpiresAt = expiry;
      _updateOrganizationSessionStatus();
    } catch (_) {
      /* The existing session remains authoritative. */
    } finally {
      maintaining = false;
    }
  }

  void _updateOrganizationSessionStatus() {
    final next = bridge.status;
    if (widget.cachedOrganizationRead == null) {
      if ((next == 'restored' && status == 'session-paused') ||
          ['session-paused', 'restoring'].contains(next)) {
        status = next;
      }
      return;
    }
    if (next == status ||
        !['restored', 'session-paused', 'restoring'].contains(next)) {
      return;
    }
    if (next == 'restored' && !workspace.hasLoaded) return;
    status = next;
    if (next != 'restored') {
      // Drop the online display and pending page reply; only the admitted
      // cache remains visible while paused.
      retireOrganizationScope();
      _updateCachedOrganization();
    } else if (!organizationReady) {
      unawaited(loadOrganizationSection());
    }
  }

  final tileDisplay = TileDisplayPreference(createTileDisplayStore());
  int automaticTicks = 0;
  Timer? expiryTick;
  int now() => widget.clock?.call() ?? DateTime.now().millisecondsSinceEpoch;
  @override
  void initState() {
    super.initState();
    final setupProgress = widget.offlineSetupProgress;
    _settingsProviders = ProviderContainer(
      overrides: [
        if (setupProgress != null)
          offlineSetupSource.overrideWithValue(setupProgress),
      ],
    );
    if (setupProgress != null) {
      // The card follows the setup, not a snapshot taken when the page built.
      _setupSubscription = _settingsProviders.listen(offlineSetup, (_, _) {
        if (mounted) setState(() {});
      });
    }
    WidgetsBinding.instance.addObserver(this);
    _watchAccountFrame();
    unawaited(tileDisplay.load());
    bridge = widget.bridge ?? createBrowserSession();
    store = CodeStore(_ReadTransport(bridge));
    workspace = ReadWorkspaceController(
      bridge: bridge,
      clock: now,
      initialCodesFrequency: widget.initialCodesFrequency == null
          ? null
          : (owner) =>
                widget.initialCodesFrequency?.call(owner) ?? Future.value(null),
    );
    workspace.captureWorkspaceStamp = widget.captureWorkspaceStamp;
    workspace.publishSnapshot = widget.publishSnapshot;
    // A winner-only change - a pin or tag edit from another device - bumps the
    // organization area and leaves entries alone, so the bootstrap has to be
    // refetched on its own or the pin never lands (app#725).
    workspace.onAreasChanged = (changed) async {
      if (!changed.contains('organization')) return const <String>{};
      final refresh = widget.refreshOrganization;
      if (refresh != null) {
        if (!await refresh()) return const <String>{};
        if (mounted) unawaited(loadOrganizationSection());
        return const {'organization'};
      }
      // Web has no bootstrap refetch, so the section load is the only
      // organization read here and its outcome decides. A load that did not
      // land leaves the version behind, and the next probe asks again.
      await loadOrganizationSection();
      return _organizationLoadLanded
          ? const {'organization'}
          : const <String>{};
    };
    workspace.addListener(workspaceChanged);
    // The extension's session never supplies website sharing/import methods.
    // Do not start the observer there: listen evaluates its source eagerly.
    if (!isExtensionPopup(bridge)) {
      _scopeProviders.listen(accountCodesRouteInputs(workspace), (
        previous,
        next,
      ) {
        if (previous != next && _hasCodesRouteShell) {
          _scheduleAccountFrame(previous, next);
        }
      });
    }
    widget.organizationAdmissionChanges?.addListener(
      _organizationAdmissionChanged,
    );
    widget.organizationAdmissionChanges?.addListener(_offlineReadinessChanged);
    widget.cachedOrganizationChanges?.addListener(_updateCachedOrganization);
    widget.cachedOrganizationChanges?.addListener(_offlineReadinessChanged);
    widget.organizationRollbacks?.addListener(_organizationRollbacksChanged);
    widget.reconciledOrganization?.addListener(_acceptReconciledOrganization);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onWorkspaceReady?.call(workspace);
    });
    final Object cacheBridge = bridge;
    if (cacheBridge is ProfileCacheBridge) {
      // Seed the header from the persistent identity cache before any
      // network answer, so an offline launch still shows the photo, name
      // and email. The web store is per-sign-in and misses this wildcard
      // read; the native store answers it. A later online restore re-reads
      // scoped to the owner and sign-in and replaces or clears this copy.
      final Object asyncCache = bridge;
      if (asyncCache is ProfileCacheAsyncRead) {
        unawaited(
          asyncCache.profileReadDeferred('', '').then((raw) {
            final seeded = parseCachedProfile(raw);
            if (seeded != null && mounted && cachedProfile == null) {
              cachedProfile = seeded;
            }
          }),
        );
      }
      cacheBridge.onProfileRevoked(() {
        if (!mounted) return;
        // Another tab ended this sign-in: show the skeleton, and make any
        // overview request already in flight land nowhere.
        revision++;
        workspace.resetSources();
        setState(() {
          resetIdentity();
          busy = false;
          message = '';
        });
        // Converge on the truth: still signed in reloads the account, ended
        // goes to sign-in through the usual paths.
        if (status == 'restored') unawaited(refresh());
      });
    }
    expiryTick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && status == 'authenticating' && bridge.status != status) {
        status = bridge.status;
        message = authFailureMessage;
      }
      if (mounted) unawaited(maintainSession());
      if (mounted &&
          status == 'restored' &&
          securityRequested &&
          !busy &&
          ++securityTicks >= 30) {
        securityTicks = 0;
        unawaited(refreshSecurity());
      }
      if (mounted && status == 'restored' && !busy && ++automaticTicks >= 30) {
        automaticTicks = 0;
        if (!widget.workspaceEnabled ||
            (accountOpen &&
                !organizationReady &&
                !organizationBusy &&
                widget.navigation == null)) {
          unawaited(refresh());
        }
      }
      // Local state check, no network: subscribe once the page is restored and
      // an account page is showing; drop the subscription when it is not.
      if (mounted && status == 'restored' && accountPagesShown > 0) {
        listenSecurity();
        // A read dropped without a result (the session went away while it was
        // in flight) leaves no state and no error. Read again as soon as the
        // session is back, once: a read that fails sets securityFailed, which
        // stops this and shows Retry.
        if (securityRequested &&
            securityInfo == null &&
            !securityFailed &&
            securityFlight == null &&
            !busy) {
          unawaited(refreshSecurity());
        }
      } else if (securityUnsubscribe != null) {
        stopSecurityListening();
      }
      if (mounted && status == 'restored') {
        // The extension popup owns its single live socket; the hidden workspace
        // controller must not open a second one.
        if (widget.workspaceEnabled && !isExtensionPopup(bridge)) {
          workspace.tick();
        }
        if (bridge is! SessionContinuityBridge &&
            ((widget.accountOnly &&
                    accountExpiresAt != null &&
                    now() >= accountExpiresAt!) ||
                store.sessionExpired(now()))) {
          clearOrganization();
          store.clear();
          status = 'sign-in-required';
          message = 'Browser access expired. Sign in again.';
        }
      }
    });
    initialize();
  }

  String get authFailureMessage {
    final Object progress = bridge;
    if (progress is! AuthProgressBridge || progress.authFailure.isEmpty) {
      return '';
    }
    return switch (progress.authFailure) {
      'expired' => 'Sign-in took too long. Please start again.',
      'missing-attempt' =>
        'This sign-in attempt is no longer available. Start again in this tab.',
      'rate-limited' =>
        'Too many sign-in attempts. Wait a minute and try again.',
      'service-unavailable' ||
      'exchange-unavailable' ||
      'verification-unavailable' => 'Could not reach the sign-in service. Check your connection and try again.',
      'passkey-not-completed' =>
        'Passkey verification did not complete. Please try again.',
      _ => 'Sign-in did not finish. Please try again.',
    };
  }

  Future<void> initialize() async {
    try {
      await bridge.ready;
      if (!mounted) return;
      status = bridge.status;
      message = authFailureMessage;
      if (status == 'restored') {
        accountOpen = false;
        applyRoute(widget.navigation, direct: true);
        if (accountOpen) workspace.suspend(preserve: true);
        // A Google connect that just returned may have changed the picture
        // while the sign-in stayed the same. Read the notice first, drop the
        // static copy, and make the live overview load before judging it.
        if (bridge is GoogleConnectBridge) {
          pendingLinkResult = (bridge as GoogleConnectBridge)
              .takeGoogleLinkResult();
          if (pendingLinkResult.isNotEmpty) {
            forceOverview = true;
            dropStaticProfile();
          }
        }
        await refresh();
        if (mounted) showGoogleLinkResult();
        // A browser extension waiting for approval gets one explicit
        // confirmation. The bridge sends nothing until the user presses Connect.
        if (mounted && bridge is DesktopConnectBridge) {
          unawaited(
            showDesktopConnectDialog(context, bridge as DesktopConnectBridge),
          );
        }
        if (mounted && bridge is ExtensionConnectBridge) {
          unawaited(
            showExtensionConnectDialog(
              context,
              bridge as ExtensionConnectBridge,
            ),
          );
        }
      }
    } catch (_) {
      if (mounted) message = 'Could not check this browser session.';
    } finally {
      if (mounted) busy = false;
    }
  }

  bool _wasSettingsOffline = false;

  bool get _hasCodesRouteShell =>
      widget.workspaceEnabled &&
      ['restored', 'session-paused', 'restoring'].contains(status) &&
      !accountOpen &&
      !isExtensionPopup(bridge) &&
      widget.navigation != 'invite' &&
      !_recoveryStages.containsKey(widget.navigation);

  String? seenWorkspaceOwner;
  void workspaceChanged() {
    // The regular expiry/paint tick doesn't change native catalog evidence.
    // Still react to scope, lifecycle, runtime and real workspace changes.
    if (!workspace.clockOnlyNotification) _offlineReadinessChanged();
    if (!mounted) return;
    final owner = workspace.store.ownerId;
    if (seenWorkspaceOwner != null && seenWorkspaceOwner != owner) {
      retireOrganizationScope();
    }
    seenWorkspaceOwner = owner;
    _organizationAdmissionChanged();
    _updateCachedOrganization();
    _updateOrganizationSessionStatus();
    if (workspace.sessionEnded) {
      status = 'sign-in-required';
    } else if (!workspace.signedIn) {
      status = bridge.status;
    }
    final recovered = _wasSettingsOffline && !settingsOffline;
    _wasSettingsOffline = accountOpen && settingsOffline;
    if (recovered &&
        status == 'restored' &&
        accountOpen &&
        accountPagesShown > 0 &&
        securityRequested) {
      unawaited(refreshSecurity());
    }
    if (workspace.hasLoaded &&
        status == 'restored' &&
        !organizationReady &&
        !organizationBusy) {
      unawaited(loadOrganizationSection());
    }
    // Codes chrome requests a host frame only when its route inputs change.
    // Tiles see every tick, and the Codes list and Sharing picker already
    // observe confirmed name edits. Refresh, removal, lifecycle and transport
    // notices, and all other routes, retain the broader host paint.
    if (!(workspace.clockOnlyNotification ||
            workspace.entryLabelsOnlyNotification) ||
        !_hasCodesRouteShell) {
      _scheduleAccountFrame(null, 0);
    }
  }

  /// Web phone sign-in. The requester keeps the pending request, its key and
  /// the claim in the browser; adoption happens inside the session consumer, and
  /// this page then refreshes exactly as after any other sign-in.
  void openPhoneSignIn(bool remember) {
    final session = bridge;
    if (session is! PhoneRequesterBridge || busy || status == 'restored') {
      return;
    }
    final PhoneRequesterBridge b = session as PhoneRequesterBridge;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (pageContext) => PhoneSigninRequesterPage(
          start: b.phoneStart,
          restart: b.phoneRestart,
          watch: b.phoneWatch,
          claim: () async {
            if (!mounted) throw StateError('session_changed');
            // A retry after a lost response finds the session already adopted.
            await b.phoneClaim(remember: remember);
            if (!mounted) return;
            await run(() async {});
            if (status != 'restored') {
              throw StateError('phone_sign_in_not_adopted');
            }
            if (pageContext.mounted) Navigator.of(pageContext).pop();
          },
        ),
      ),
    );
  }

  Future<void> run(
    Future<void> Function() action, {
    bool loadAfter = true,
  }) async {
    final attempt = ++revision;
    busy = true;
    message = '';
    messageIsError = false;
    try {
      await action();
      if (!mounted || attempt != revision) return;
      if (loadAfter && bridge.status == 'restored' && workspace.sessionEnded) {
        workspace.resetSession();
      }
      status = workspace.sessionEnded ? 'sign-in-required' : bridge.status;
      if (status == 'restored' && loadAfter) {
        await loadAccount(attempt);
      } else if (status == 'sign-in-required') {
        messageIsError = true;
        message = authFailureMessage.isNotEmpty
            ? authFailureMessage
            : 'Sign-in did not finish. Start again when sign-in is available.';
      }
    } catch (error) {
      if (!mounted || attempt != revision) return;
      // A failed action on a session that survives is the same owner: keep the
      // last known extra-verification position so the tile shows it, disabled,
      // while the settings re-read, instead of falling back to a spinner.
      final keptOwner = sessionOwner;
      final keptPosition = lastExtraVerification;
      clearOrganization();
      store.clear();
      status = bridge.status;
      messageIsError = true;
      message = OtpErrorMessage.fromError(error).message;
      // The failed action wiped the security state; an open Account &
      // security page re-reads it so the tile recovers instead of sticking.
      if (status == 'restored' && accountPagesShown > 0) {
        if (keptOwner != null && keptPosition != null) {
          _setSessionIdentity(keptOwner, null);
          _settingsSecurity.displayVerification(keptOwner, keptPosition);
        }
        securityRequested = true;
        unawaited(refreshSecurity());
      }
    } finally {
      if (mounted && attempt == revision) {
        busy = false;
        // A hint that landed while this action ran gets one catch-up read.
        if (overviewAgain) {
          overviewAgain = false;
          unawaited(refreshOverviewQuietly());
        }
      }
    }
  }

  /// Signed-in connect: no sign-out, no login screen. The browser goes to
  /// Google and comes back to this page with the session restored.
  Future<void> connectGoogle() async {
    final b = bridge as GoogleConnectBridge;
    final attempt = ++revision;
    setState(() {
      busy = true;
      message = '';
    });
    var left = false;
    try {
      final reason = await b.connectGoogle();
      if (!mounted || attempt != revision) return;
      left = reason.isEmpty;
      if (!left) {
        setState(
          () => message = switch (reason) {
            'already_linked' => 'Google is already connected.',
            'no_passkey' => 'Add a passkey first, then you can connect Google.',
            'retry' => 'Too many tries. Wait a little and try again.',
            'signin' => 'Browser access expired. Sign in again.',
            _ => 'Could not start Google. Try again.',
          },
        );
      }
    } catch (_) {
      if (mounted && attempt == revision) {
        setState(() {
          messageIsError = true;
          message = 'Could not start Google. Try again.';
        });
      }
    } finally {
      // While the browser is leaving, keep the button busy.
      if (mounted && attempt == revision && !left) {
        setState(() => busy = false);
      }
    }
  }

  void showGoogleLinkResult() {
    final result = pendingLinkResult;
    pendingLinkResult = '';
    final text = switch (result) {
      // The account overview owns whether Google is connected. The notice
      // only reports, so it never claims more than the overview shows.
      'connected' =>
        overview?.google == true
            // The Passkeys screen has nothing to do with Google.
            ? (passkeysOpen ? '' : 'Google connected.')
            : 'Could not confirm that Google is connected. Check below.',
      'restart' => 'Google was not connected. Try again.',
      'mismatch' => 'That Google account does not use this account\'s email, so it was not connected.',
      _ => '',
    };
    if (text.isNotEmpty) message = text;
  }

  Future<void> refresh() => run(() async {
    await loadAccount(revision);
  }, loadAfter: false);
  Future<void> fetchOverview(int attempt) async {
    if (overviewInFlightRevision == attempt) return;
    overviewInFlightRevision = attempt;
    overviewAttempted = true;
    final SessionResponse info;
    try {
      info = await bridge.read('/v1/manage/account');
    } finally {
      if (overviewInFlightRevision == attempt) overviewInFlightRevision = -1;
    }
    if (!mounted || attempt != revision || status != 'restored') return;
    if (info.status == 401) {
      workspace.clear();
      bridge.clear();
      clearOrganization();
      store.clear();
      status = 'sign-in-required';
      message = 'Browser access expired. Sign in again.';
      return;
    }
    if (info.status != 200) {
      if (overview != null) overviewStale = true;
      return;
    }
    final v = parseAccountOverview(jsonDecode(info.body));
    if (v != null) {
      overview = v;
      overviewStale = false;
      overviewFetchedAt = DateTime.now();
      final owner = sessionOwner, key = sessionKey;
      if (bridge is ProfileCacheBridge &&
          owner != null &&
          key != null &&
          bridge.status == 'restored') {
        (bridge as ProfileCacheBridge).profileWrite(
          owner,
          key,
          v.email,
          v.picture,
          name: v.name,
        );
      }
    } else if (overview != null) {
      // A 200 with the wrong shape is a failed refresh, not a new status.
      overviewStale = true;
    }
  }

  /// The account page just appeared without an overview (its header came from
  /// the cache): fetch it once.
  Future<void> ensureOverview() async {
    // Restoration may have fetched for this exact appearance before the
    // page mounted. Consume that attempt once, including a failed attempt.
    // Never carry it into a later appearance or use a time-based throttle.
    final prepared = overviewPreparedRevision == revision;
    overviewPreparedRevision = null;
    if (prepared && overview != null) return;
    if (overview != null && status == 'restored' && mounted) {
      // Already held but possibly old: the Account page shows security
      // status, so read it again without the loading bar.
      if (overviewInFlightRevision == revision) return;
      overviewFetchedAt = null;
      final attempt = revision;
      try {
        await fetchOverview(attempt);
      } catch (_) {
        if (mounted && attempt == revision) overviewStale = true;
      }
      overviewFetchedAt = null;
      if (mounted) setState(() {});
      drainOverviewAgain(attempt);
      return;
    }
    if (overview != null ||
        overviewLoading ||
        overviewInFlightRevision == revision ||
        overviewAttempted ||
        !mounted ||
        status != 'restored' ||
        sessionOwner == null) {
      return;
    }
    final attempt = revision;
    overviewLoading = true;
    try {
      await fetchOverview(attempt);
    } catch (_) {
    } finally {
      if (mounted) overviewLoading = false;
      drainOverviewAgain(attempt);
    }
  }

  Timer? identityRetry;
  int identityRetries = 0, identityRetryGen = 0;
  (String, int)? identityRetryFor;

  void stopIdentityRetry() {
    identityRetry?.cancel();
    identityRetry = null;
    identityRetryGen++;
    identityRetries = 0;
    identityRetryFor = null;
  }

  /// The session identity view is optional, but the browser import needs it:
  /// without it the Add key dialog says Google export import is unavailable
  /// for the rest of the session. A single failed read (network, 5xx, a
  /// token renewal in flight) must not decide that, so re-read it a few times
  /// (2s, 6s, 15s per owner and sign-in revision). Only a MISSING key is
  /// filled, only for the same owner, revision and retry generation, only from
  /// a fresh, well-formed answer; it never replaces an identity. Any reset,
  /// sign-out, owner or revision change cancels it and restarts the budget.
  void scheduleIdentityRetry(String owner, int attempt) {
    identityRetry?.cancel();
    if (identityRetryFor != (owner, attempt)) {
      identityRetryFor = (owner, attempt);
      identityRetries = 0;
      identityRetryGen++;
    }
    if (identityRetries >= 3) return;
    final gen = identityRetryGen;
    final wait = const [2, 6, 15][identityRetries++];
    bool current() =>
        mounted &&
        gen == identityRetryGen &&
        attempt == revision &&
        status == 'restored' &&
        sessionOwner == owner &&
        sessionKey == null;
    identityRetry = Timer(Duration(seconds: wait), () async {
      if (!current()) return;
      String? sid;
      try {
        final r = await bridge.read('/v1/manage/session?view=cache-v1');
        final v = r.status == 200 ? jsonDecode(r.body) : null;
        if (v is Map<String, dynamic> &&
            v.keys.length == 3 &&
            v['ownerId'] == owner &&
            v['expiresAt'] is int &&
            (v['expiresAt'] as int) > now() &&
            v['sessionId'] is String &&
            sessionIdPattern.hasMatch(v['sessionId'] as String)) {
          sid = v['sessionId'] as String;
        }
      } catch (_) {}
      if (!current()) return;
      if (sid == null) {
        scheduleIdentityRetry(owner, attempt);
        return;
      }
      identityRetries = 0;
      _setSessionIdentity(owner, sid);
    });
  }

  Future<void> loadAccount(int attempt) async {
    if (widget.workspaceEnabled && !accountOpen) {
      await workspace.refresh();
      if (workspace.sessionEnded) {
        status = 'sign-in-required';
        resetIdentity();
        return;
      }
    }
    if (!mounted || attempt != revision || bridge.status != 'restored') return;
    final response = await bridge.read('/v1/manage/session');
    if (!mounted || attempt != revision) return;
    if (response.status == 401) {
      bridge.clear();
      status = 'sign-in-required';
      return;
    }
    if (response.status != 200) {
      if (widget.workspaceEnabled && !accountOpen) return;
      throw const ClientFailure();
    }
    final value = jsonDecode(response.body);
    if (value is! Map<String, dynamic> ||
        value.keys.length != 2 ||
        value['ownerId'] is! String ||
        (value['ownerId'] as String).isEmpty ||
        (value['ownerId'] as String).length > 256 ||
        value['expiresAt'] is! int ||
        (value['expiresAt'] as int) <= now()) {
      throw const FormatException('Invalid session metadata');
    }
    accountExpiresAt = value['expiresAt'] as int;
    final cache = bridge is ProfileCacheBridge
        ? bridge as ProfileCacheBridge
        : null;
    final owner = value['ownerId'] as String;
    // The opt-in identity view. Any failure (old API, 400, bad shape, another
    // owner) means no cache; the account page works without it.
    String? sid;
    if (cache != null) {
      try {
        final r = await bridge.read('/v1/manage/session?view=cache-v1');
        if (!mounted || attempt != revision || status != 'restored') return;
        final v = r.status == 200 ? jsonDecode(r.body) : null;
        if (v is Map<String, dynamic> &&
            v.keys.length == 3 &&
            v['ownerId'] == owner &&
            v['expiresAt'] is int &&
            v['sessionId'] is String &&
            sessionIdPattern.hasMatch(v['sessionId'] as String)) {
          sid = v['sessionId'] as String;
        }
      } catch (_) {}
    }
    if (sessionOwner != null &&
        (sessionOwner != owner ||
            (sessionKey != null && sid != null && sessionKey != sid))) {
      retireOrganizationScope();
    }
    if (sessionOwner != owner || sessionKey != sid) {
      // Another account or another sign-in: nothing from before may show.
      workspace.resetSources();
      cachedProfile = null;
      overview = null;
      overviewAttempted = false;
    }
    _setSessionIdentity(owner, sid);
    if (sid != null) stopIdentityRetry();
    if (cache != null && sid == null) scheduleIdentityRetry(owner, attempt);
    if (cache != null && sessionKey != null && cachedProfile == null) {
      cachedProfile = cache.profileRevoked
          ? null
          : parseCachedProfile(cache.profileRead(owner, sessionKey!));
      if (mounted && attempt == revision && cachedProfile != null) {
        setState(() {});
      }
    }
    // The overview is only needed where the account page shows, or to refresh
    // a copy older than a day. A fresh cached header needs no request.
    // Security status (passkeys, Google, recovery) is read live whenever the
    // Account page shows, so a copy already held needs no read on open.
    final categoryDoesNotNeedOverview =
        widget.navigation != null &&
        (accountOpen || !widget.workspaceEnabled) &&
        settingsCategory != SettingsCategory.account;
    final skip =
        !forceOverview &&
        (categoryDoesNotNeedOverview ||
            accountPagesShown == 0 &&
                (overview != null ||
                    cachedProfile?.isFresh(
                          DateTime.now().millisecondsSinceEpoch,
                        ) ==
                        true));
    if (!skip) {
      if (widget.workspaceEnabled && !accountOpen) {
        try {
          await fetchOverview(attempt);
        } catch (_) {
          // The avatar is optional; keep the usable workspace on read failure.
        }
      } else {
        await fetchOverview(attempt);
        if (mounted &&
            attempt == revision &&
            accountPagesShown == 0 &&
            settingsCategory == SettingsCategory.account &&
            !passkeysOpen) {
          overviewPreparedRevision = overview != null && !overviewStale
              ? attempt
              : null;
        }
      }
    }
    if (!skip) forceOverview = false;
    if (!mounted || attempt != revision || status != 'restored') return;
  }

  /// Live organization feeding the unified workspace. Never edit a stale copy
  /// while a reload is about to replace it.
  /// Whether the last [loadOrganizationSection] actually read the organization.
  /// False when it returned early (unmounted, not restored, already busy) and
  /// false when the read failed, so a caller can tell "I refreshed it" from
  /// "there was nothing to refresh" (app#725 review).
  bool get _organizationLoadLanded =>
      _scopeProviders.read(organizationFrame).loadLanded;
  set _organizationLoadLanded(bool value) =>
      _scopeProviders.read(organizationFrame.notifier).loadLanded(value);

  Future<void> loadOrganizationSection([int? attempt]) async {
    _organizationLoadLanded = false;
    final mine = attempt ?? revision;
    final epoch = organizationEpoch;
    if (!mounted ||
        status != 'restored' ||
        bridge.status != 'restored' ||
        organizationBusy) {
      return;
    }
    // No editable copy while the live one loads: edits made on a copy that
    // is about to be replaced would be lost.
    _updateOrganizationFrame(busy: true, ready: false);
    try {
      if (!widget.workspaceEnabled) {
        await store.load(now, includePrivateInbox: true);
      }
      if (mounted &&
          mine == revision &&
          epoch == organizationEpoch &&
          bridge.status == 'restored') {
        await loadOrganization();
        _organizationLoadLanded = true;
      }
    } catch (_) {
      if (mounted && epoch == organizationEpoch) organizationReady = false;
    } finally {
      if (mounted && epoch == organizationEpoch) {
        organizationBusy = false;
        _organizationAdmissionChanged();
      }
    }
  }

  void listenSecurity({bool catchUp = true}) {
    if (securityUnsubscribe != null ||
        !mounted ||
        status != 'restored' ||
        bridge is! AuthEntryBridge ||
        bridge is! RealtimeBridge) {
      return;
    }
    securityUnsubscribe = (bridge as RealtimeBridge).realtimeSubscribe(
      onSecurityHint,
    );
    // An already-open socket sends no new 'connect', so close the gap between
    // the entry read and this subscription with one coalesced catch-up.
    if (catchUp && (securityLoading || securityInfo != null)) {
      securityTrailing = true;
      drainSecurityHint();
    }
  }

  void stopSecurityListening() {
    final stop = securityUnsubscribe;
    securityUnsubscribe = null;
    securitySpacing?.cancel();
    securitySpacing = null;
    securityCooling = false;
    securityTrailing = false;
    stop?.call();
  }

  /// 'connect' (after every socket open) closes the gap while disconnected;
  /// 'changed' is a server hint. Nothing is fetched on a timer.
  void onSecurityHint(String reason) {
    if (!mounted || accountPagesShown <= 0 || status != 'restored') return;
    if (reason != 'connect' && reason != 'changed') return;
    securityTrailing = true;
    drainSecurityHint();
  }

  bool overviewAgain = false;

  void drainOverviewAgain(int attempt) {
    if (!mounted ||
        attempt != revision ||
        status != 'restored' ||
        busy ||
        overviewInFlightRevision != -1 ||
        !overviewAgain) {
      return;
    }
    overviewAgain = false;
    unawaited(refreshOverviewQuietly());
  }

  /// Hint-driven overview read. It never sets busy and never overlaps a user
  /// action (run() reloads the account itself) or another overview read; a hint
  /// that lands meanwhile earns one trailing read.
  Future<void> refreshOverviewQuietly() async {
    if (!mounted || status != 'restored') return;
    if (busy || overviewInFlightRevision != -1) {
      overviewAgain = true;
      return;
    }
    try {
      // Profile and host phase changes already schedule the frame.
      await fetchOverview(revision);
    } catch (_) {
      // Keep the last view; the next hint or entry retries.
    }
    if (overviewAgain && mounted && !busy) {
      overviewAgain = false;
      unawaited(refreshOverviewQuietly());
    }
  }

  void drainSecurityHint() {
    if (!securityTrailing || !mounted) return;
    if (accountPagesShown <= 0 || status != 'restored') {
      securityTrailing = false;
      return;
    }
    if (securityLoading) return; // loadSecurity drains again when it finishes
    if (securityCooling) return; // the spacing timer drains again
    securityCooling = true;
    securitySpacing = Timer(const Duration(seconds: 1), () {
      securitySpacing = null;
      securityCooling = false;
      drainSecurityHint();
    });
    securityTrailing = false;
    // A hint also means the overview or organization may have changed. The
    // overview reload is quiet: no busy state, no disabled controls.
    unawaited(refreshOverviewQuietly());
    if (accountOpen &&
        !organizationReady &&
        !organizationBusy &&
        widget.navigation == null) {
      unawaited(loadOrganizationSection());
    }
    unawaited(refreshSecurity().then((_) => drainSecurityHint()));
  }

  /// Rows of the security status. The server already returns only unexpired
  /// rows for this session; this never hides one by comparing a server time to
  /// the device clock (clock skew would hide valid requests).
  List<Map> liveSecurityRows(String key) => [
    for (final raw in (securityInfo?[key] as List? ?? const []))
      if (raw is Map) raw,
  ];

  List<String>? approvalChoices(Map raw) {
    final c = raw['choices'];
    if (c is! List ||
        c.length != 3 ||
        c.any((n) => n is! String || !RegExp(r'^[1-9][0-9]$').hasMatch(n)) ||
        c.toSet().length != 3) {
      return null;
    }
    return c.cast<String>();
  }

  Future<void> refreshSecurity() async {
    try {
      await loadSecurity();
    } catch (_) {
      // Keep the last view; the next automatic check retries without changing
      // account settings or approving a request.
    }
  }

  /// Retry for the security status notices. A tap while a read is in flight
  /// changes nothing: the flight already owns the next read.
  void retrySecurity() {
    if (securityLoading) return;
    unawaited(refreshSecurity());
    // The flight has marked itself loading by now; rebuild so Retry shows
    // disabled until the read lands.
    setState(() {});
  }

  Future<void>? securityFlight;
  // The flight belongs to one identity (organizationEpoch). A call made under a
  // different epoch never joins it, and a finished old flight never clears the
  // state of the flight that replaced it.
  int? securityFlightEpoch;
  Object? securityFlightToken;
  bool securityRerun = false;
  ({int epoch, String text, Object token})? _securityAwaitingReadback;

  /// Reads the security status. A call that lands while a read is already in
  /// flight does not return early on that read: the read may have started
  /// before the caller's change, so it asks for one more read that starts now
  /// and waits for it. A read that is already known to be stale is discarded.
  Future<void> loadSecurity() {
    if (bridge is! AuthEntryBridge || status != 'restored') {
      return Future.value();
    }
    final running = securityFlight;
    if (running != null && securityFlightEpoch == organizationEpoch) {
      securityRerun = true;
      return running;
    }
    // Registered before the loop starts: a read that calls back into this
    // method synchronously must find the flight, not start a second one.
    final token = Object();
    final done = Completer<void>();
    securityFlight = done.future;
    securityFlightEpoch = organizationEpoch;
    securityFlightToken = token;
    securityRerun = false;
    _securityReadLoop(token).then(done.complete, onError: done.completeError);
    return done.future;
  }

  /// Most reads one flight makes when changes keep arriving during it.
  static const _securityReadCap = 4;

  /// After a request the server already accepted: read the settings back. A
  /// failed or unconfirmed read-back never reports the request as failed and
  /// never invites repeating it. [committed] is true only when the call changed
  /// the setting itself, not when it only created a request to approve.
  Future<void> confirmSecurity({bool committed = true}) async {
    final epoch = organizationEpoch, attempt = revision;
    try {
      await loadSecurity();
    } catch (_) {
      if (!mounted || epoch != organizationEpoch || attempt != revision) {
        return;
      }
      messageIsError = true;
      message = committed
          ? 'That change went through, but the current setting could not be confirmed. Wait for the setting to refresh before making another change.'
          : 'Your request was accepted, but the current settings could not be confirmed. Wait for the settings to refresh before sending another request.';
      _securityAwaitingReadback = (
        epoch: epoch,
        text: message,
        token: Object(),
      );
    }
  }

  Future<void> _securityReadLoop(Object token) async {
    final epoch = organizationEpoch;
    bool alive() =>
        mounted &&
        epoch == organizationEpoch &&
        identical(securityFlightToken, token) &&
        bridge.status == 'restored';
    // The very first read subscribes before it starts, so a hint during it is
    // not lost and the later entry subscription needs no duplicate catch-up.
    if (securityInfo == null || accountPagesShown > 0) {
      listenSecurity(catchUp: false);
    }
    _settingsSecurity.begin();
    // securityFailed stays as it is while the read runs: a retry keeps its
    // notice on screen (with Retry disabled) until the read lands.
    Object? lastError;
    var reads = 0;
    try {
      do {
        securityRerun = false;
        reads++;
        final waiting = _securityAwaitingReadback;
        try {
          final value = jsonDecode(
            await (bridge as AuthEntryBridge).security('status'),
          );
          if (!alive()) return;
          if (securityRerun) {
            // A fresh read was asked for while this one ran, so this answer may
            // predate the change and never decides the state. At the cap there
            // is no read left: report the state as unconfirmed, never apply it.
            if (reads < _securityReadCap) continue;
            lastError = const _SecurityUnconfirmed();
          } else {
            if (value is! Map<String, dynamic> ||
                value['enabled'] is! bool ||
                value['pending'] is! List ||
                value['changes'] is! List) {
              throw const FormatException('Invalid security state');
            }
            lastError = null;
            setState(() {
              _settingsSecurity.verified(value, sessionOwner);
              // Only a current, valid read dispatched after this exact wait
              // notice resolves it. Leave unrelated messages alone.
              if (waiting != null &&
                  waiting.epoch == epoch &&
                  identical(waiting.token, _securityAwaitingReadback?.token)) {
                _securityAwaitingReadback = null;
                if (message == waiting.text) message = '';
              }
            });
          }
        } catch (e) {
          if (!alive()) return;
          if (securityRerun && reads < _securityReadCap) continue;
          lastError = e;
        }
      } while (securityRerun && reads < _securityReadCap);
      if (lastError != null) {
        _settingsSecurity.readFailed();
        throw lastError;
      }
    } finally {
      if (identical(securityFlightToken, token)) {
        _settingsSecurity.settle();
        securityRerun = false;
        securityFlight = null;
        securityFlightEpoch = null;
        securityFlightToken = null;
        if (securityTrailing) drainSecurityHint();
      }
    }
  }

  bool get clientApprovalAvailable =>
      bridge is RecoveryBridge &&
      (bridge as RecoveryBridge).enrolledClientApprovalAvailable;

  Future<void> changeSecurity(bool enabled, bool otherClient) async {
    if (otherClient && !clientApprovalAvailable) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        constraints: settingsDialogConstraints,
        title: Text(
          enabled
              ? 'Require extra verification?'
              : 'Turn off extra verification?',
        ),
        content: Text(
          enabled
              ? 'On new devices, Google alone will no longer be enough. You will also need a passkey, or a number match on another eligible signed-in device. Remembered devices do not need this extra step. Turning this on needs a passkey check. Email-only recovery, if enabled, can still recover the account after seven days without this extra proof.'
              : 'Google alone will be enough on new devices again. Verify this change with your passkey.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(enabled ? 'Continue' : 'Turn off'),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    await run(() async {
      final b = bridge as AuthEntryBridge;
      if (otherClient) {
        final value = jsonDecode(await b.security('request-change', enabled));
        _settingsSecurity.request(value['changeId'] as String);
        message = 'Open Security on your other device to approve this exact change, then check here.';
      } else {
        await b.security('toggle', enabled);
      }
      await confirmSecurity(committed: !otherClient);
      // A dropped change must never read as a silent no-op: when the
      // read-back contradicts the requested position, say so.
      if (!otherClient &&
          mounted &&
          !securityFailed &&
          securityInfo != null &&
          securityInfo!['enabled'] is bool &&
          securityInfo!['enabled'] != enabled) {
        setState(() {
          messageIsError = true;
          message = 'That change did not go through. Check the setting, then try again.';
        });
      }
    });
  }

  /// Forgets everything identity-related held in this tab.
  /// Throws away the static identity (memory and stored copy) and the overview,
  /// so nothing stale shows while a Google change is checked against the server.
  void dropStaticProfile() {
    cachedProfile = null;
    overview = null;
    overviewAttempted = false;
    final Object b = bridge;
    if (b is ProfileCacheBridge) b.profileClear();
  }

  String pendingLinkResult = '';
  bool forceOverview = false;

  void resetIdentity() {
    overviewAgain = false;
    overviewPreparedRevision = null;
    if (!disposingOrganization) {
      cachedProfile = null;
      overview = null;
      overviewStale = false;
    }
    stopIdentityRetry();
    _setSessionIdentity(null, null);
    overviewAttempted = false;
    overviewFetchedAt = null;
    // The cached extra-verification position belongs to the old identity.
    if (!disposingOrganization) _settingsSecurity.reset();
  }

  void clearOrganization() {
    accountExpiresAt = null;
    resetIdentity();
    securityRequested = false;
    stopSecurityListening();
    retireOrganizationScope();
  }

  Future<bool> loadOrganization({bool checkOnly = false}) async {
    if (widget.cachedOrganizationRead != null && bridge.status != 'restored') {
      return false;
    }
    final epoch = organizationEpoch;
    final request = ++organizationRequest;
    final owner = tagOwner;
    final rankScope = workspace.codesFrequencyScope;
    final rankLoad = workspace.codesFrequencyLoad;
    final scope = widget.sharingIdentity;
    final admission = widget.organizationAdmission?.call();
    if (admission != null && admission.owner == owner) {
      _requestedOrganizationAdmission = admission.token;
    }
    final needsCheck = tagChecksNeeded[owner];
    final response = await bridge.organize('GET', '');
    if (!mounted ||
        epoch != organizationEpoch ||
        request != organizationRequest ||
        scope != widget.sharingIdentity ||
        owner != tagOwner) {
      return false;
    }
    if (response.status == 401) {
      workspace.clear();
      bridge.clear();
      clearOrganization();
      store.clear();
      status = 'sign-in-required';
      return false;
    }
    if (response.status != 200) {
      if (!checkOnly) organizationReady = false;
      return false;
    }
    if (response is CachedOrganizationResponse) {
      if (!checkOnly && widget.cachedOrganizationRead != null) {
        // Never promote the native fallback to the authenticated projection.
        // Read it through the scoped cache lane, which can withdraw it.
        _updateCachedOrganization();
        return false;
      }
      if (checkOnly) return false;
    }
    try {
      final document = jsonDecode(response.body) as Map<String, dynamic>;
      if (organizationReady &&
          (document['revision'] as int) < organization.revision) {
        return false;
      }
      _restoreOrganization(document);
      final authoritative = response is! CachedOrganizationResponse;
      if (authoritative && !checkOnly && owner != null) {
        workspace.acceptAuthenticatedCodesFrequency(
          owner,
          document['ranking'],
          requestedScope: rankScope,
          requestedLoad: rankLoad,
        );
      }
      if (authoritative &&
          needsCheck != null &&
          needsCheck == tagChecksNeeded[owner] &&
          organization.revision > needsCheck.submittedRevision) {
        tagChecksNeeded.remove(owner);
        _updateOrganizationFrame(changed: true);
      }
      return authoritative;
    } catch (_) {
      if (!checkOnly) organizationReady = false;
      return false;
    }
  }

  void _restoreOrganization(Map<String, dynamic> document) {
    // Keep preferences for ids absent from the current entry snapshot.
    // A partial view must never become a destructive replacement PUT.
    final retained = (document['entries'] as List)
        .whereType<Map>()
        .map((e) => e['entryId'])
        .whereType<String>();
    organization.restore(document, {
      ...(widget.workspaceEnabled ? workspace.store : store).entries.map(
        (e) => e.id,
      ),
      ...retained,
    });
    organizationSnapshot++;
    _updateOrganizationFrame(ready: true, changed: true);
    if (_preferCachedOrganization) _updateCachedOrganization();
  }

  Future<void> checkTagChanges() async {
    if (!tagCheckNeeded ||
        organizationBusy ||
        tagWriteInFlight ||
        status != 'restored') {
      return;
    }
    final epoch = organizationEpoch;
    organizationBusy = true;
    try {
      await loadOrganization(checkOnly: true);
    } catch (_) {
      // Keep the advisory even if the server is still unavailable.
    } finally {
      if (mounted && epoch == organizationEpoch) {
        organizationBusy = false;
      }
    }
  }

  Future<TagSaveResult> saveOrganizationQuietly(
    OrganizationStore editing,
  ) async {
    final owner = tagOwner;
    if (owner == null ||
        !identical(editing, _editingOrganization) ||
        organizationBusy ||
        tagWriteInFlight) {
      return const TagSaveResult(
        TagSaveState.rejected,
        'Tags are not ready to save',
      );
    }
    final epoch = organizationEpoch;
    final sentRevision = editing.revision;
    final authenticatedDraft = identical(editing, organization);
    final enqueue = _enqueueCachedOrganization;
    // If an earlier save is still unconfirmed, don't silently rebase this
    // new edit if it loses the revision check. Show the refreshed list instead.
    final priorUnconfirmed = tagCheckNeeded;
    bool current() =>
        mounted && epoch == organizationEpoch && owner == tagOwner;
    tagWritesInFlight.add(owner);
    _updateOrganizationFrame(busy: true, changed: true);
    try {
      final body = jsonEncode({
        'revision': sentRevision,
        'document': editing.document(),
      });
      if (!authenticatedDraft) {
        final kept = await enqueue?.call(body) ?? false;
        if (current()) _updateCachedOrganization();
        return kept
            ? const TagSaveResult(TagSaveState.queued)
            : const TagSaveResult(
                TagSaveState.rejected,
                'This tag edit could not be queued. Check the current tags and try again.',
              );
      }
      SessionResponse? response;
      try {
        final b = bridge;
        response = b is SingleDispatchTagBridge
            ? await (b as SingleDispatchTagBridge).writeTagsOnce(body)
            : await b.organize('PUT', body);
      } catch (_) {
        // The write may still be in flight or have applied before reply loss.
      }
      // Offline the bridge queues the save: it replays with reconciliation
      // when connectivity returns.
      if (status != 'restored' && response?.status == 200) {
        _updateCachedOrganization();
        return const TagSaveResult(TagSaveState.queued);
      }
      final code = response?.status;
      if (code == null || code == 401 || code >= 500) {
        if (mounted) {
          final earlierRevision = tagChecksNeeded[owner]?.submittedRevision;
          if (earlierRevision == null || sentRevision >= earlierRevision) {
            tagChecksNeeded[owner] = (submittedRevision: sentRevision);
          }
        }
        return const TagSaveResult(
          TagSaveState.unconfirmed,
          'No confirmation from the server',
        );
      }
      if (response is QueuedTagWriteResponse) {
        return const TagSaveResult(TagSaveState.queued);
      }
      if (current() && (code == 200 || code == 409)) {
        var serverRead = false;
        try {
          serverRead = await loadOrganization();
        } catch (_) {
          if (current()) organizationReady = false;
        }
        if (code == 409 &&
            !priorUnconfirmed &&
            serverRead &&
            current() &&
            organizationReady &&
            organization.revision > sentRevision) {
          return const TagSaveResult(
            TagSaveState.refreshedConflict,
            "The server didn't accept the change",
          );
        }
      }
      if (code == 409 && priorUnconfirmed) {
        return const TagSaveResult(
          TagSaveState.rejected,
          'Tags changed on the server. Check the current tags before trying again.',
        );
      }
      return code == 200
          ? const TagSaveResult(TagSaveState.saved)
          : const TagSaveResult(
              TagSaveState.rejected,
              "The server didn't accept the change",
            );
    } finally {
      tagWritesInFlight.remove(owner);
      if (mounted) {
        _updateOrganizationFrame(busy: current() ? false : null, changed: true);
      }
    }
  }

  Future<bool> saveOrganization(
    OrganizationStore editing, {
    PinSaveIntent? pinIntent,
  }) async {
    if (!identical(editing, _editingOrganization) ||
        organizationBusy ||
        tagWriteInFlight) {
      return false;
    }
    const pinQueueFailure =
        'This pin edit could not be queued. Check the current pins and try again.';
    const pinSaveFailure =
        "Couldn't save your pins and tags. Your last saved choices are shown.";
    const pinConnectionFailure =
        "Couldn't reach the server to save your pins and tags. Your last saved choices are shown. Try again.";
    final epoch = organizationEpoch;
    final owner = tagOwner;
    final scope = widget.sharingIdentity;
    final messageRevision = _messageRevision;
    final submittedRevision = editing.revision;
    final earlierFailure = _pinFailure;
    var acceptedPin = false;
    final retriesEarlierFailure =
        pinIntent != null &&
        earlierFailure != null &&
        earlierFailure.epoch == epoch &&
        earlierFailure.intent.pinned == pinIntent.pinned &&
        setEquals(earlierFailure.intent.entryIds, pinIntent.entryIds);

    void reportFailure(String text) {
      messageIsError = true;
      message = text;
      if (pinIntent != null) {
        _pinFailure = (intent: pinIntent, epoch: epoch, instance: Object());
      }
    }

    // The write receipt confirms a revision, not the pin projection: the
    // server can retain newer field values when it commits the document.
    bool acceptedPinReceipt(SessionResponse response) {
      if (pinIntent == null ||
          response.status != 200 ||
          response is CachedOrganizationResponse ||
          response is QueuedTagWriteResponse) {
        return false;
      }
      try {
        final receipt = jsonDecode(response.body);
        return receipt is Map<String, dynamic> &&
            receipt.length == 2 &&
            receipt['ok'] == true &&
            receipt['revision'] is int &&
            receipt['revision'] == submittedRevision + 1;
      } catch (_) {
        return false;
      }
    }

    void reportPinReadback(String text, {bool retryable = false}) {
      if (mounted &&
          epoch == organizationEpoch &&
          owner == tagOwner &&
          scope == widget.sharingIdentity &&
          status == 'restored' &&
          bridge.status == 'restored' &&
          _messageRevision == messageRevision &&
          (message.isEmpty || retriesEarlierFailure)) {
        if (retryable) {
          reportFailure(text);
        } else {
          messageIsError = true;
          message = text;
        }
      }
    }

    void reportMissingReadback() => reportPinReadback(
      "Couldn't confirm your pin change. Refresh to see what's pinned.",
    );

    bool finish(bool saved) {
      if (saved &&
          retriesEarlierFailure &&
          mounted &&
          epoch == organizationEpoch &&
          messageIsError &&
          identical(_pinFailure?.instance, earlierFailure.instance)) {
        message = '';
      }
      return saved;
    }

    final authenticatedDraft = identical(editing, organization);
    final enqueue = _enqueueCachedOrganization;
    organizationBusy = true;
    try {
      final body = jsonEncode({
        'revision': submittedRevision,
        'document': editing.document(),
      });
      if (!authenticatedDraft) {
        final kept = await enqueue?.call(body) ?? false;
        if (!mounted || epoch != organizationEpoch) return false;
        _updateCachedOrganization();
        if (!kept) reportFailure(pinQueueFailure);
        return finish(kept);
      }
      final response = await bridge.organize('PUT', body);
      if (!mounted || epoch != organizationEpoch) return false;
      if (status != 'restored') {
        // Queued offline: show the projection that now includes this edit.
        if (response.status == 200) _updateCachedOrganization();
        return finish(response.status == 200);
      }
      if (response.status != 200) reportFailure(pinSaveFailure);
      acceptedPin = acceptedPinReceipt(response);
      final refreshed = await loadOrganization();
      if (acceptedPin && pinIntent != null) {
        if (!refreshed) {
          reportMissingReadback();
        } else {
          // The revision receipt is not a per-entry result. A newer winner
          // can keep the current pin different even though the PUT was accepted.
          final current = organization.view();
          if (pinIntent.entryIds.any(
            (id) => current.preferencesFor(id)?.pinned != pinIntent.pinned,
          )) {
            reportPinReadback(
              "Couldn't keep your pin change. The current pins are shown.",
              retryable: true,
            );
            // The fresh projection already replaced the optimistic draft.
            return false;
          }
        }
      }
      return finish(response.status == 200 && organizationReady);
    } catch (_) {
      if (!mounted || epoch != organizationEpoch) return false;
      organizationReady = false;
      if (acceptedPin) {
        reportMissingReadback();
      } else {
        reportFailure(pinConnectionFailure);
      }
      rethrow;
    } finally {
      if (mounted && epoch == organizationEpoch) {
        organizationBusy = false;
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // A lock or resume can arrive after the page is gone.
    if (_scopeClosed) return;
    _offlineReadinessForeground = state == AppLifecycleState.resumed;
    _offlineReadinessChanged();
    workspace.setForeground(_offlineReadinessForeground);
    if (state == AppLifecycleState.resumed) {
      if (widget.workspaceEnabled && !accountOpen) {
        workspace.resume();
        unawaited(workspace.refresh());
      }
      unawaited(maintainSession());
      if (securityRequested && accountPagesShown > 0 && status == 'restored') {
        unawaited(refreshSecurity());
      }
    }
    // Focus changes do not end the session or discard valid records. Per-code
    // expiry is still enforced by the live clock and before copying.
  }

  @override
  void dispose() {
    // Everything below runs while the tree is being finalized, so the container
    // is marked gone first: a late callback must not read it, and the retirement
    // below must not write to it (app#669).
    _scopeClosed = true;
    revision++;
    _setupSubscription?.close();
    _settingsProviders.dispose();
    stopIdentityRetry();
    widget.onWorkspaceClosed?.call(workspace);
    workspace.removeListener(workspaceChanged);
    widget.organizationAdmissionChanges?.removeListener(
      _organizationAdmissionChanged,
    );
    widget.organizationAdmissionChanges?.removeListener(
      _offlineReadinessChanged,
    );
    widget.cachedOrganizationChanges?.removeListener(_updateCachedOrganization);
    widget.cachedOrganizationChanges?.removeListener(_offlineReadinessChanged);
    widget.organizationRollbacks?.removeListener(_organizationRollbacksChanged);
    widget.queueUnreadable?.removeListener(_queueUnreadableChanged);
    widget.reconciledOrganization?.removeListener(
      _acceptReconciledOrganization,
    );
    workspace.dispose();
    batchSlot.dispose();
    expiryTick?.cancel();
    stopSecurityListening();
    disposingOrganization = true;
    clearOrganization();
    _settingsProviders.dispose();
    // Stop the lifecycle observer before the container goes: a lock or resume
    // callback can arrive after dispose, and it reads the container.
    _scopeClosed = true;
    WidgetsBinding.instance.removeObserver(this);
    _scopeProviders.dispose();
    tileDisplay.dispose();
    tagDialogEpoch.dispose();
    store.clear();
    super.dispose();
  }

  Future<void> assignPrivate(UnassignedCode code) async {
    if (!widget.assignmentEnabled ||
        bridge is! AssignmentBridge ||
        status != 'restored' ||
        !code.active(now())) {
      return;
    }
    final assignment = bridge as AssignmentBridge;
    if ([
      'unknown',
      'pending',
      'submitting',
    ].contains(assignment.assignmentState)) {
      final assigned = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => AssignmentDialog(
          bridge: assignment,
          sourceId: '',
          eventId: '',
          entryId: '',
        ),
      );
      if (mounted && assigned == true) workspace.refreshAfterMutation();
      return;
    }
    final epoch = revision;
    final owned = _settingsProviders
        .read(codesWorkspace(workspace))
        .data
        .entries
        .where((entry) => entry.manage)
        .toList();
    final target = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        constraints: const BoxConstraints(maxWidth: 400),
        title: const Text('Choose an owned entry'),
        children: [
          for (final entry in owned)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, entry.id),
              child: Text(
                '${entry.service}${entry.account.isEmpty ? '' : ' · ${entry.account}'}',
              ),
            ),
        ],
      ),
    );
    if (!mounted ||
        target == null ||
        epoch != revision ||
        status != 'restored' ||
        !code.active(now()) ||
        !store.visibleUnassigned(now()).contains(code) ||
        !store.entries.any((entry) => entry.id == target && entry.manage)) {
      return;
    }
    final assigned = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AssignmentDialog(
        bridge: bridge as AssignmentBridge,
        sourceId: code.sourceId,
        eventId: code.eventId,
        entryId: target,
      ),
    );
    if (mounted && assigned == true) workspace.refreshAfterMutation();
  }

  Future<void> copyPrivate(UnassignedCode code) async {
    if (status != 'restored' ||
        !code.active(now()) ||
        !store.visibleUnassigned(now()).contains(code)) {
      return;
    }
    try {
      await Clipboard.setData(ClipboardData(text: code.value));
      if (mounted) {
        OtpNotices.of(context).show(
          'Code copied. Other apps may retain clipboard contents.',
          severity: OtpNoticeSeverity.success,
        );
      }
    } catch (_) {
      if (mounted) {
        OtpNotices.of(context)
            .show('Could not copy code.', severity: OtpNoticeSeverity.error);
      }
    }
  }

  Future<void> copyAssigned(ReceivedCode code) async {
    final epoch = organizationEpoch;
    if (status != 'restored' || !store.visibleCodes(now()).contains(code)) {
      return;
    }
    try {
      await Clipboard.setData(ClipboardData(text: code.value));
      if (mounted &&
          epoch == organizationEpoch &&
          status == 'restored' &&
          store.visibleCodes(now()).contains(code)) {
        try {
          await bridge.copied(code.entryId, now());
        } catch (_) {
          /* Clipboard success does not depend on ranking sync. */
        }
      }
      if (mounted) {
        OtpNotices.of(context).show(
          'Code copied. Other apps may retain clipboard contents.',
          severity: OtpNoticeSeverity.success,
        );
      }
    } catch (_) {
      if (mounted) {
        OtpNotices.of(context)
            .show('Could not copy code.', severity: OtpNoticeSeverity.error);
      }
    }
  }

  /// Asks before signing out when changes have not synced yet, because signing
  /// out throws them away. Returns true to go ahead.
  Future<bool> confirmSignOutWithUnsynced(int? n) async {
    if (n == 0) return true;
    final unknown = n == null || n < 0;
    final go = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: unknown,
        title: Text(
          unknown ? 'Unsynced changes?' : 'Some changes have not synced',
        ),
        content: Text(
          unknown
              ? 'Could not check this device. Signing out may lose unsynced changes.'
              : n == 1
              ? '1 change made on this device has not reached the server yet. '
                    'If you sign out now it will be lost.'
              : '$n changes made on this device have not reached the server yet. '
                    'If you sign out now they will be lost.',
        ),
        actions: [
          TextButton(
            key: const Key('signout-keep'),
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Stay signed in'),
          ),
          TextButton(
            key: const Key('signout-discard'),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(unknown ? 'Sign out anyway' : 'Sign out and lose them'),
          ),
        ],
      ),
    );
    return go == true && mounted;
  }

  bool _scopedSignOutDecisionInFlight = false;

  Future<void> signOutBrowser() async {
    if (busy) return;
    final capture = widget.captureSettingsDeviceSignOut;
    if (capture != null) {
      if (_scopedSignOutDecisionInFlight) return;
      _scopedSignOutDecisionInFlight = true;
      try {
        SettingsDeviceSignOutTarget? target;
        try {
          target = await capture();
        } catch (_) {}
        if (!mounted || busy) return;
        if (target == null) {
          setState(
            () => message =
                'Could not verify which session to sign out. Try again.',
          );
          return;
        }
        if (!target.current() ||
            !await confirmSignOutWithUnsynced(target.pendingCount) ||
            !mounted ||
            busy ||
            !target.current()) {
          return;
        }
        await signOutScopedNative(
          target.execute,
          mayPresent: target.mayPresentResult,
        );
        return;
      } finally {
        _scopedSignOutDecisionInFlight = false;
      }
    }
    final count = _settingsProviders.read(
      _signOutWarningCount((bridge, Object())),
    );
    if (!await confirmSignOutWithUnsynced(count) || !mounted || busy) return;
    final scoped = bridge;
    if (scoped is ScopedNativeSignOutBridge &&
        (scoped as ScopedNativeSignOutBridge).canUseProtectedSignOut) {
      await signOutScopedNative(
        (scoped as ScopedNativeSignOutBridge).signOutWithProtectedReceipt,
      );
      return;
    }
    revision++;
    clearOrganization();
    workspace.clear();
    store.clear();
    try {
      final b = bridge;
      if (b is ConfirmedLogoutBridge) {
        setState(() {
          busy = true;
          message = 'Signing out...';
        });
        final confirmed = await (b as ConfirmedLogoutBridge).logoutAndWait();
        message = confirmed
            ? 'Signed out.'
            : (b as ConfirmedLogoutBridge).retainsLocalOnLogoutFailure
            ? 'Could not sign out. You are still signed in. Try again.'
            : 'Signed out on this browser. Could not confirm server sign-out.';
      } else {
        bridge.logout();
        message = 'Signing out...';
      }
    } catch (_) {
      message = 'Could not open signout. Local access is cleared but the saved browser session is not revoked.';
    }
    if (!mounted) return;
    setState(() {
      status = bridge.status;
      busy = false;
    });
  }

  Future<void> signOutScopedNative(
    Future<ScopedSignOutResult> Function() run, {
    bool Function()? mayPresent,
  }) async {
    setState(() {
      busy = true;
      message = 'Signing out...';
    });
    var outcome = ScopedSignOutResult.unconfirmed;
    try {
      outcome = await run();
    } catch (_) {
      // The bridge must return, not throw, after it positively observes 204.
      // It owns protected journaling and the old credential cleanup fence.
    }
    if (!mounted) return;
    if (mayPresent?.call() == false) {
      setState(() {
        if (message == 'Signing out...') message = '';
        busy = false;
      });
      return;
    }
    if (outcome == ScopedSignOutResult.complete ||
        outcome == ScopedSignOutResult.confirmedCleanupPending) {
      revision++;
      clearOrganization();
      workspace.clear();
      store.clear();
    }
    setState(() {
      status = bridge.status;
      busy = false;
      message = switch (outcome) {
        ScopedSignOutResult.unconfirmed =>
          'Could not confirm sign-out. Your offline copy was kept.',
        ScopedSignOutResult.confirmedWithoutLocalRetirement => 'The server confirmed sign-out, but this device could not finish cleanup.',
        ScopedSignOutResult.confirmedRetirementInProgress => 'The server confirmed sign-out. This device is still finishing cleanup.',
        ScopedSignOutResult.confirmedCleanupPending =>
          'Signed out. Local cleanup is still pending.',
        ScopedSignOutResult.complete => 'Signed out.',
      };
    });
  }

  Widget sectionTitle(String t) => Padding(
    padding: const EdgeInsets.only(top: 8, bottom: 4),
    child: Text(
      t,
      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
    ),
  );

  /// Cards size to their content. Loading rows show a skeleton in place of
  /// each value, so the height does not depend on whether data has arrived.
  Widget stableSettingsCard(String title, List<Widget> children) =>
      settingsCard(title, children);

  bool get _canFirstPasskey =>
      overview?.passkeys == 0 &&
      bridge is FirstPasskeyBridge &&
      (bridge as FirstPasskeyBridge).firstPasskeyAvailable;

  Future<void> addPasskey() => run(() async {
    if (_canFirstPasskey) {
      await (bridge as FirstPasskeyBridge).firstPasskey();
    } else {
      await (bridge as AdditionalPasskeyBridge).addPasskey();
    }
    await loadAccount(revision);
  });

  bool get _hasPasskey {
    final n = overview?.passkeys;
    return n != null && n >= 1;
  }

  SignInMethodCapabilities _signInCapabilities(
    BrowserSessionBridge host,
    AccountProfileView profile,
  ) {
    final o = profile.overview;
    final google = o?.google == true;
    return (
      firstPasskey:
          o?.passkeys == 0 &&
          host is FirstPasskeyBridge &&
          (host as FirstPasskeyBridge).firstPasskeyAvailable,
      additionalPasskey: host is AdditionalPasskeyBridge,
      connectGoogle:
          o != null &&
          !google &&
          host is GoogleConnectBridge &&
          (host as GoogleConnectBridge).googleConnectAvailable,
      disconnectGoogle:
          google &&
          host is GoogleLinkBridge &&
          (host as GoogleLinkBridge).googleDisconnectAvailable,
    );
  }

  Future<void> disconnectGoogle() async {
    final passkeys = overview?.passkeys;
    if (passkeys == null) return;
    // Never offered without a passkey (the button is disabled); a stale tap
    // does nothing either. The server enforces the same rule.
    if (passkeys < 1) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        constraints: settingsDialogConstraints,
        title: const Text('Disconnect Google?'),
        content: const Text(
          'Devices signed in with Google are signed out, including this one if you signed in with Google. Sign-ins with a passkey stay signed in, and your Gmail connections are not affected. You can connect Google again later.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Disconnect'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    var result = 'Google disconnected. You sign in with your passkeys.';
    var refused = false;
    try {
      await (bridge as GoogleLinkBridge).disconnectGoogle();
    } on RecoveryRefused {
      refused = true;
    } catch (_) {
      // Anything else could have committed. Never claim it did not.
      result = 'We could not confirm that. Google may have been disconnected. Check below before trying again.';
    }
    if (!mounted) return;
    // The picture may be gone: forget the static copy before the fresh read.
    setState(dropStaticProfile);
    await refresh();
    if (!mounted) return;
    if (refused) {
      // A refusal is generic (a cancelled passkey check, a stale change, or
      // nothing left to disconnect). The fresh account state says which.
      result = overview?.google != true
          ? 'Google is already disconnected.'
          : !_hasPasskey
          ? 'Add a passkey first, then you can disconnect Google.'
          : 'Google was not disconnected. Try again if you still want to.';
    }
    setState(() => message = result);
  }

  Widget signInMethods(SignInMethodsView methods) {
    final loading = methods.loading;
    final google = methods.googleConnected;
    final passkeys = methods.passkeyCount;
    return stableSettingsCard('Sign-in methods', [
      if (widget.phoneSignIn != null) widget.phoneSignIn!,
      ListTile(
        key: const Key('settings-passkeys-row'),
        contentPadding: EdgeInsets.zero,
        leading: Icon(Icons.key_outlined, color: context.pal.accent),
        title: const Text(
          'Passkeys',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        subtitle: loading
            ? const RedactedText('0 registered')
            : Text('$passkeys registered'),
        trailing: const Icon(Icons.chevron_right),
        onTap: () {
          setState(() {
            passkeysOpen = true;
            message = '';
          });
          navigated(settingsPasskeysRoute);
        },
      ),
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: LayoutBuilder(
          builder: (context, box) {
            // On a very narrow card the 40 px icon slot and a button with an icon
            // leave the status text one word wide, so the button drops its icon.
            final narrow = box.maxWidth < 300;
            // Large text in a tight slot cannot fit the action beside the
            // status at all: the action drops below it instead of squeezing
            // the text to one letter per line or overflowing the card.
            final stack =
                MediaQuery.textScalerOf(context).scale(1) > 1.5 &&
                box.maxWidth < 360;
            Widget button(IconData icon, String label, VoidCallback? press) =>
                narrow
                ? OutlinedButton(onPressed: press, child: Text(label))
                : OutlinedButton.icon(
                    onPressed: press,
                    icon: Icon(icon),
                    label: Text(label),
                  );
            // Same leading slot as a ListTile row (a test pins the match), so
            // the icons and titles of every sign-in method line up.
            const icon = SizedBox(
              width: 40,
              child: Align(
                alignment: Alignment.centerLeft,
                child: _GoogleMark(),
              ),
            );
            final text = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Google',
                  // Same base style a ListTile title uses, so it matches
                  // the rows above it.
                  style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: context.pal.ink,
                  ),
                ),
                loading
                    ? ExcludeSemantics(
                        child: Text(
                          'Connected',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.transparent,
                            backgroundColor: context.pal.line,
                          ),
                        ),
                      )
                    : Text(
                        !google
                            ? 'Not connected'
                            : methods.hasPasskey
                            ? 'Connected'
                            : 'Connected. Add a passkey to disconnect.',
                        maxLines: !google || methods.hasPasskey ? 1 : null,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: context.pal.muted),
                      ),
              ],
            );
            final action = loading
                // Invisible, but as tall as the real button, so the row does
                // not change height when the status arrives.
                ? ExcludeSemantics(
                    child: Opacity(
                      opacity: 0,
                      child: button(Icons.link_off, 'Disconnect', null),
                    ),
                  )
                : google
                ? (methods.disconnectGoogle
                      ? button(
                          Icons.link_off,
                          'Disconnect',
                          busy || !methods.hasPasskey ? null : disconnectGoogle,
                        )
                      // Stacked: the icon slot already gives the row a
                      // ListTile's height, so no spacer is needed below.
                      : (stack ? null : const SizedBox(height: 40)))
                : methods.connectGoogle
                ? button(Icons.link, 'Connect', busy ? null : connectGoogle)
                // A signed-in bridge without the signed-in connect never falls
                // back to the signed-out Google sign-in, which would log out.
                : ExcludeSemantics(
                    child: Opacity(
                      opacity: 0,
                      child: button(Icons.link_off, 'Disconnect', null),
                    ),
                  );
            if (stack) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      icon,
                      Expanded(child: text),
                    ],
                  ),
                  if (action != null)
                    Padding(
                      padding: const EdgeInsets.only(left: 40),
                      child: action,
                    ),
                ],
              );
            }
            return Row(
              children: [
                icon,
                Expanded(child: text),
                const SizedBox(width: 8),
                ?action,
              ],
            );
          },
        ),
      ),
      if (methods.repeatGoogleSignIn)
        OutlinedButton.icon(
          onPressed: busy ? null : () => run(() => bridge.start('google')),
          icon: const Icon(Icons.login),
          label: const Text('Sign in with Google again to add a passkey'),
        ),
    ]);
  }

  List<Widget> protectionItems(AccountIdentityView binding) {
    if (bridge is! AuthEntryBridge) return const [];
    return [
      if (securityInfo == null && settingsOffline)
        // Offline: no read is running, so no spinner and no error. The last
        // known position for this sign-in shows disabled when we have it.
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Extra verification on new devices'),
          subtitle: const Text(_verificationCopy),
          trailing:
              lastExtraVerificationOwner != null &&
                  lastExtraVerificationOwner == binding.owner &&
                  lastExtraVerification != null
              ? Switch(
                  value: lastExtraVerification!,
                  onChanged: null,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                )
              : null,
        )
      else if (securityInfo == null && securityFailed)
        // The owner (the security read) clears this on the next good read.
        OtpNotice(
          key: const Key('security-load-failed'),
          title: 'Extra verification on new devices',
          message: 'Verification settings could not load.',
          dismiss: OtpNoticeDismiss.manual,
          actionLabel: 'Retry',
          // Null while a read is in flight: Retry shows disabled.
          onAction: securityLoading ? null : retrySecurity,
        )
      else if (securityInfo == null)
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Extra verification on new devices'),
          subtitle: const Text(_verificationCopy),
          // Only the state loads: a spinner when it was never read, else the
          // last known position for this sign-in, disabled until the live
          // read lands. The cached position is display-only, never an
          // authorization input.
          trailing:
              lastExtraVerificationOwner != null &&
                  lastExtraVerificationOwner == binding.owner &&
                  lastExtraVerification != null
              ? Switch(
                  value: lastExtraVerification!,
                  onChanged: null,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                )
              : const SettingsSwitchLoading(),
        )
      else ...[
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Extra verification on new devices'),
          subtitle: const Text(_verificationCopy),
          value: securityInfo!['enabled'] as bool,
          onChanged: busy || settingsOffline
              ? null
              : (enabled) => changeSecurity(enabled, false),
        ),
        if (_recovery == null && securityInfo!['enabled'] == true)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: RecoveryProtectionNotice(),
          ),
        if (clientApprovalAvailable)
          OutlinedButton.icon(
            onPressed: busy
                ? null
                : () =>
                      changeSecurity(!(securityInfo!['enabled'] as bool), true),
            icon: const Icon(Icons.devices),
            label: const Text('Verify change with another signed-in device'),
          ),
        if (clientApprovalAvailable && settingChange != null)
          OutlinedButton(
            onPressed: busy
                ? null
                : () => run(() async {
                    await (bridge as AuthEntryBridge).security(
                      'consume-change',
                      false,
                      settingChange!,
                    );
                    _settingsSecurity.request(null);
                    await confirmSecurity();
                  }),
            child: const Text('Check approval for security change'),
          ),
        // New-device sign-in requests show on Home only (number match).
        if (clientApprovalAvailable)
          for (final raw in liveSecurityRows('changes'))
            if (raw['changeId'] is String)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        raw['enabled'] == true
                            ? 'Turn extra verification ON?'
                            : 'Turn extra verification OFF?',
                      ),
                      const Text(
                        'Approve only if you requested this exact change on your other device.',
                      ),
                      OutlinedButton.icon(
                        onPressed: busy
                            ? null
                            : () => run(() async {
                                await (bridge as AuthEntryBridge).security(
                                  'approve-change',
                                  false,
                                  raw['changeId'] as String,
                                );
                                await confirmSecurity();
                              }),
                        icon: const Icon(Icons.verified_user_outlined),
                        label: const Text('Approve security change'),
                      ),
                    ],
                  ),
                ),
              ),
      ],
    ];
  }

  RecoveryBridge? get _recovery =>
      bridge is RecoveryBridge && (bridge as RecoveryBridge).recoveryAvailable
      ? bridge as RecoveryBridge
      : null;

  /// The app knows there is no connection: the session is paused, or the
  /// workspace read already lost the transport. Server-dependent settings
  /// sections show their last known or static state, disabled, behind the
  /// single offline status card - no scattered spinners or load errors.
  late final _workspaceSettingsOffline = Provider<bool>(
    (ref) =>
        watchProjection(ref, workspace, () => workspace.settingsOfflineView),
  );

  bool get settingsOffline =>
      status == 'session-paused' ||
      _settingsProviders.read(_workspaceSettingsOffline);

  Widget accountSecurityPage(
    AccountIdentityView binding,
    SignInMethodsView methods,
  ) {
    final r = _recovery;
    final identity = (binding.epoch, binding.binding);
    final liveIdentity = (organizationEpoch, sessionOwner, sessionKey);
    final items = [
      ?widget.localDeviceUnlockSetting,
      ?widget.localSecuritySetting,
      OfflineGate(
        offline: settingsOffline,
        child: Column(children: protectionItems(binding)),
      ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (overviewStale && overview != null && !settingsOffline)
          const Padding(
            padding: EdgeInsets.only(bottom: 8),
            child: OtpNotice(
              key: Key('overview-stale'),
              severity: OtpNoticeSeverity.warning,
              message: 'Could not refresh. What is shown may be out of date.',
              dismiss: OtpNoticeDismiss.manual,
            ),
          ),
        OfflineGate(offline: settingsOffline, child: signInMethods(methods)),
        if (r != null)
          RecoveryPanel(
            bridge: r,
            extraVerificationEnabled: securityInfo?['enabled'] == true,
            sections: const {
              RecoverySection.emailRecovery,
              RecoverySection.devices,
            },
            beforeEmailRecovery: items.isEmpty ? null : Column(children: items),
            // Returning to this page shows the last known state, disabled,
            // while the live read runs, never a spinner in place of a switch.
            identity: identity,
            cachedStatus:
                binding.owner != null &&
                    _securityView.recovery?.identity == identity
                ? _securityView.recovery?.status
                : null,
            offline: settingsOffline,
            refreshListenable: widget.statusRefreshListenable,
            onStatus: (v) {
              if (mounted &&
                  !disposingOrganization &&
                  liveIdentity ==
                      (organizationEpoch, sessionOwner, sessionKey)) {
                _settingsSecurity.displayRecovery(identity, v);
              }
            },
            sectionCard: stableSettingsCard,
            devicesCard: (children) => OfflineGate(
              offline: settingsOffline,
              child: devicesSection(children),
            ),
          )
        else ...[
          if (items.isNotEmpty) stableSettingsCard('Protection', items),
        ],
      ],
    );
  }

  /// Last section of Account & security: where this account is signed in.
  Widget devicesSection(List<Widget> devices) {
    return KeyedSubtree(
      key: const Key('devices-section'),
      child: stableSettingsCard('Devices & sessions', devices),
    );
  }

  Widget passkeysPage(AccountIdentityView binding) {
    final r = _recovery;
    return r == null
        ? settingsCard('Passkeys', const [
            OtpNotice(
              key: Key('passkeys-unavailable'),
              message: 'Passkeys could not load here.',
              dismiss: OtpNoticeDismiss.manual,
            ),
          ])
        : RecoveryPanel(
            bridge: r,
            extraVerificationEnabled: securityInfo?['enabled'] == true,
            identity: (binding.epoch, binding.binding),
            offline: settingsOffline,
            sections: const {RecoverySection.passkeys},
            sectionCard: (title, children) => Padding(
              padding: const EdgeInsets.only(bottom: 72),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: children,
              ),
            ),
          );
  }

  Widget? settingsFooter() {
    if (status == 'unsupported' ||
        !(widget.signOutEnabled ?? widget.loginEnabled)) {
      return null;
    }
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: OutlinedButton.icon(
        key: const Key('browser-sign-out'),
        onPressed: busy ? null : signOutBrowser,
        icon: const Icon(Icons.logout),
        label: const Text('Sign out'),
      ),
    );
  }

  Widget settingsScaffold({bool paused = false}) => UncontrolledProviderScope(
    container: _settingsProviders,
    child: Consumer(
      builder: (context, ref, _) {
        ref.watch(settingsSecurity);
        final profile = ref.watch(settingsProfile);
        final methods = ref.watch(
          settingsSignInMethods(_signInCapabilities(bridge, profile)),
        );
        ref.watch(accountHostRouteState);
        ref.watch(accountRoute);
        ref.watch(accountOfflineReadiness);
        final workspaceOffline = ref.watch(_workspaceSettingsOffline);
        final organization = _organizationView;
        final selection = _scopeProviders.read(accountShareSelection);
        return _settingsScaffold(
          paused: paused,
          workspaceOffline: workspaceOffline,
          organization: organization,
          identity: _identityView,
          profile: profile,
          methods: methods,
          selectedShares:
              selection != null && selection.scope == sharingIdentity
              ? selection.entries
              : null,
        );
      },
    ),
  );

  Widget _settingsScaffold({
    required bool paused,
    required bool workspaceOffline,
    required AccountOrganizationView organization,
    required AccountIdentityView identity,
    required AccountProfileView profile,
    required SignInMethodsView methods,
    required Set<String>? selectedShares,
  }) {
    return LayoutBuilder(
      builder: (context, box) {
        final overview = profile.overview;
        final cachedProfile = profile.cached;
        final wide = box.maxWidth > settingsWideBreakpoint;
        final inCategory = !wide && settingsCategory != null;
        // One offline concept for the whole settings page: a paused session
        // or a workspace that lost its transport. Every server-dependent
        // section degrades behind the single status card below.
        final offline = paused || workspaceOffline;
        final canContinueSession = paused && widget.showManualSettingsRestore;
        // The browser host can support sharing even when its paused session
        // cannot supply a live client. Keep capability separate from access.
        final settingsSharingClient = offline ? null : sharingClient;
        final host = bridge;
        final showSharingSettings =
            settingsSharingClient != null ||
            (offline &&
                (widget.sharingClient != null ||
                    (host is SharingManagementBridge &&
                        (host as SharingManagementBridge).sharingAvailable)));
        return Scaffold(
          floatingActionButton: passkeysOpen && methods.addPasskey && !offline
              ? FloatingActionButton.extended(
                  key: const Key('add-passkey-fab'),
                  onPressed: busy ? null : addPasskey,
                  icon: const Icon(Icons.add),
                  label: const Text('Add passkey'),
                )
              : null,
          appBar: AppBar(
            leading: passkeysOpen
                ? IconButton(
                    tooltip: 'Back to account and security',
                    icon: const Icon(Icons.arrow_back),
                    onPressed: () {
                      passkeysOpen = false;
                      navigated(SettingsCategory.account.route);
                    },
                  )
                : inCategory
                ? IconButton(
                    tooltip: 'Back to settings',
                    icon: const Icon(Icons.arrow_back),
                    onPressed: () {
                      settingsCategory = null;
                      navigated(settingsHubRoute);
                    },
                  )
                : widget.workspaceEnabled
                ? IconButton(
                    tooltip: 'Back to codes',
                    icon: const Icon(Icons.arrow_back),
                    onPressed: leaveSettings,
                  )
                : null,
            title: Text(
              passkeysOpen
                  ? 'Passkeys'
                  : inCategory
                  ? settingsCategory!.title
                  : 'Settings',
            ),
          ),
          body: Column(
            children: [
              // Always 4px tall, so content does not shift when it appears.
              SizedBox(
                height: 4,
                child: busy ? const LinearProgressIndicator() : null,
              ),
              if (offline)
                // The one status indicator for offline: the app's standard
                // status card, not a banner, persistent while it applies.
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: OtpNotice(
                    key: const Key('settings-offline'),
                    severity: OtpNoticeSeverity.info,
                    message: "You're offline.",
                    dismiss: OtpNoticeDismiss.persistent,
                    actionLabel: canContinueSession ? 'Continue session' : null,
                    onAction: canContinueSession
                        ? () => run(() => bridge.start('restore'))
                        : null,
                  ),
                ),
              _OperationFeedbackScope(
                container: _settingsProviders,
                builder: (feedback) => feedback.notice.isEmpty
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.all(16),
                        child: OtpError(
                          feedback.notice,
                          notice: !feedback.error,
                          onDismiss: () => message = '',
                        ),
                      ),
              ),
              Expanded(
                child: SettingsHub(
                  fillPages: const {
                    SettingsCategory.sharing,
                    SettingsCategory.transfer,
                  },
                  footer: settingsFooter(),
                  email: overview?.email ?? cachedProfile?.email,
                  name: overview?.name ?? cachedProfile?.name,
                  emailLoading:
                      overview == null &&
                      cachedProfile == null &&
                      (busy || profile.loading),
                  googlePicture: overview != null
                      ? overview.picture
                      : cachedProfile?.picture,
                  selected: settingsCategory,
                  onSelect: (c) {
                    _accountRoute.show(open: accountOpen, category: c);
                    navigated(c.route);
                    if (c != SettingsCategory.account) {
                      overviewPreparedRevision = null;
                    }
                  },
                  pages: {
                    SettingsCategory.account: _WhenShown(
                      onShown: () {
                        accountPagesShown++;
                        if (offline) {
                          // Mark the read wanted: the per-second tick starts
                          // it once the session is restored, and the panel
                          // re-reads when its offline flag lifts.
                          securityRequested = true;
                          return;
                        }
                        ensureOverview();
                        if (!securityRequested) {
                          securityRequested = true;
                          unawaited(refreshSecurity());
                        }
                        // The first status read starts above only when shown.
                        // Returning listens and catches up without a second first read.
                        listenSecurity();
                        if (securityInfo != null &&
                            status == 'restored' &&
                            securityUnsubscribe == null) {
                          unawaited(refreshSecurity());
                        }
                      },
                      onHidden: () {
                        overviewPreparedRevision = null;
                        overviewAttempted = false;
                        accountPagesShown--;
                        if (accountPagesShown <= 0) stopSecurityListening();
                      },
                      child: passkeysOpen
                          ? OfflineGate(
                              offline: offline,
                              child: passkeysPage(identity),
                            )
                          : accountSecurityPage(identity, methods),
                    ),
                    SettingsCategory.sources: SourceSettings(
                      key: ValueKey(identity.binding),
                      controller: workspace,
                      offline: offline,
                      onOpenAccount: () =>
                          navigated(SettingsCategory.account.route),
                    ),
                    SettingsCategory.display: DisplaySettings(
                      preference: tileDisplay,
                    ),
                    // Only where the client can actually list and restore. The hub
                    // builds its list from this map, so a client that cannot restore
                    // gets no row at all rather than a dead one.
                    if (bridge is EntryBinBridge)
                      SettingsCategory.recentlyDeleted: RecentlyDeletedPage(
                        bridge: bridge as EntryBinBridge,
                        // A restore is confirmed by the server: read now, past the
                        // refresh window, and make the return from Settings read.
                        onRestored: () =>
                            workspace.refreshAfterMutation(confirmed: true),
                        tickInterval: const Duration(minutes: 1),
                      ),
                    SettingsCategory.about: const AboutPage(),
                    if (showSharingSettings)
                      SettingsCategory.sharing: offline
                          ? const SharingSettingsOffline()
                          : SharingPage(
                              key: ValueKey((
                                sharingIdentity,
                                selectedShares?.toList().join(','),
                              )),
                              client: settingsSharingClient!,
                              initialEntryIds: selectedShares,
                              contacts:
                                  !kIsWeb &&
                                      defaultTargetPlatform ==
                                          TargetPlatform.android
                                  ? ChannelContactEmails()
                                  : const UnavailableContactEmails(),
                              entries: _settingsProviders.read(
                                accountSharingEntries(workspace),
                              ),
                            ),
                    SettingsCategory.transfer:
                        widget.transferPageBuilder?.call(
                          workspace.importDuplicateKeys,
                          workspace.refresh,
                        ) ??
                        widget.transferPage ??
                        webTransfer(
                          workspace.importDuplicateKeys,
                          workspace.refresh,
                        ) ??
                        const Padding(
                          padding: EdgeInsets.all(16),
                          child: Text(
                            'Transfer codes is not available on this client yet.',
                          ),
                        ),
                  },
                ),
              ),
              if (organization.busy) const LinearProgressIndicator(),
            ],
          ),
        );
      },
    );
  }

  static const _recoveryStages = {
    'recovery': LostAccessStage.choose,
    'recovery/start': LostAccessStage.startEmail,
    'recovery/finish': LostAccessStage.finishEmail,
  };

  @override
  Widget build(BuildContext context) {
    final hostView = _hostView;
    final routeView = _routeView;
    final profileView = _profileView;
    final accountOverview = profileView.overview;
    final organizationView = _organizationView;
    // View-only lost-access routes. They work signed out and carry nothing
    // but the step: every send, verify and finish stays an explicit button
    // inside the page itself.
    final stage = _recoveryStages[widget.navigation];
    if (stage != null &&
        bridge is RecoveryBridge &&
        (bridge as RecoveryBridge).recoveryAvailable) {
      return LostAccessPage(
        key: ValueKey(widget.navigation),
        bridge: bridge as RecoveryBridge,
        initialStage: stage,
        onNavigate: widget.onNavigate,
        onExit: widget.onNavigate == null ? null : () => navigated('codes'),
      );
    }
    final binding = _identityView;
    if (widget.navigation == 'invite' &&
        bridge is SharingInviteBridge &&
        hostView.phase == 'restored' &&
        binding.owner != null) {
      final host = bridge as SharingInviteBridge;
      return Scaffold(
        body: SharingAcceptPage(
          key: ValueKey((binding.binding, 'host-invite')),
          pending: host.invitePending,
          consumeOnce: true,
          autoAccept: host.inviteAutoAccept,
          acceptPending: () async {
            final r = await host.acceptPendingInvite();
            if ([400, 401, 403, 404, 429].contains(r.status)) {
              throw ClientFailure(r.status);
            }
            if (r.status != 200) throw const MutationUnconfirmed();
            final v = jsonDecode(r.body);
            if (v is! Map || v['ok'] != true || v['canDelegate'] is! bool) {
              throw const MutationUnconfirmed();
            }
            final mode = AccessMode.values
                .where((m) => m.name == v['mode'])
                .firstOrNull;
            if (mode == null) throw const MutationUnconfirmed();
            return InviteAccepted(mode, v['canDelegate'] as bool);
          },
          onOpenCodes: () {
            host.dismissInvite();
            setState(() => applyRoute('codes'));
            workspace.resume();
            workspace.refreshAfterMutation(showUpdating: true);
            navigated('codes');
          },
        ),
      );
    }
    if (isExtensionPopup(bridge)) {
      return ExtensionPopupView(bridge: bridge, clock: widget.clock);
    }
    // Held codes never outlive the session: signed out or ended drops them.
    if (!['restored', 'session-paused', 'restoring'].contains(hostView.phase) ||
        !workspace.signedIn) {
      batchSlot.dispose();
    }
    if (widget.workspaceEnabled &&
        ['restored', 'session-paused', 'restoring'].contains(hostView.phase) &&
        !routeView.open) {
      final client = sharingClient;
      final shownSharingScope = client == null ? null : sharingIdentity;
      final codesChrome = _settingsProviders.read(
        accountCodesChrome(workspace),
      );
      final usesDevice = _usesDeviceOrganization;
      final needsCached = usesDevice || !organizationView.ready;
      // Sample native admission on every host frame rather than keeping a
      // stale capability in the provider. Commands recheck it independently.
      final codesOrganization = _scopeProviders.read(
        accountCodesOrganization((
          activity: organizationView,
          phase: hostView.phase,
          usesDevice: usesDevice,
          online: organization,
          cachedDisplay: needsCached ? _displayOfflineOrganization : null,
          cachedEditingAvailable:
              needsCached &&
              !organizationView.busy &&
              !organizationView.tagWrite &&
              _visibleOfflineOrganization != null,
        )),
      );
      return ProductShell(
        // Sign-in approvals need the server. Use the workspace's offline
        // indicator rather than mounting a retry banner above local codes.
        pendingSignIns:
            hostView.phase == 'session-paused' || codesChrome.offline
            ? null
            : widget.pendingSignIns,
        // One clear readiness card instead of unexplained dashes when this
        // device cannot generate codes offline; Codes keep working online.
        statusCard: _offlineSetupCard(),
        onShareEntries: shownSharingScope == null
            ? null
            : (ids) {
                if (!mounted ||
                    shownSharingScope != sharingIdentity ||
                    sharingClient == null) {
                  return;
                }
                _scopeProviders
                    .read(accountShareSelection.notifier)
                    .select(shownSharingScope, ids);
                _scheduleAccountFrame(null, 0);
                navigated(SettingsCategory.sharing.route);
              },
        sharePanelBuilder: client == null
            ? null
            : (ids, close) => Scaffold(
                key: const Key('sharing-panel'),
                appBar: AppBar(
                  leading: IconButton(
                    tooltip: 'Back to codes',
                    icon: const Icon(Icons.arrow_back),
                    onPressed: close,
                  ),
                  title: const Text('Sharing'),
                ),
                body: SharingPage(
                  key: sharingPanelKey(sharingIdentity, ids),
                  client: client,
                  initialEntryIds: ids,
                  contacts:
                      !kIsWeb && defaultTargetPlatform == TargetPlatform.android
                      ? ChannelContactEmails()
                      : const UnavailableContactEmails(),
                  entries: _settingsProviders.read(
                    accountSharingEntries(workspace),
                  ),
                ),
              ),
        importSaver: widget.importSaver ?? webImporter,
        navigation: widget.navigation,
        onNavigate: widget.onNavigate,
        frequencyScores: widget.initialCodesFrequency == null
            ? null
            : codesChrome.frequency ?? const <String, double>{},
        organization: codesOrganization.displayed,
        organizationBusy: codesOrganization.editingDisabled,
        tagDialogEpoch: tagDialogEpoch,
        organizationEpoch: organizationEpoch,
        readOrganizationEpoch: () => organizationEpoch,
        tagCheckNeeded: codesOrganization.checkNeeded,
        onCheckTagChanges: codesOrganization.canCheck ? checkTagChanges : null,
        organizationNotice: _OperationFeedbackScope(
          container: _settingsProviders,
          builder: (feedback) => CodesOrganizationNotice(
            message: feedback.notice,
            isError: feedback.error,
            onDismiss: () => message = '',
          ),
        ),
        saveOrganization: saveOrganization,
        savePinOrganization: (editing, intent) =>
            saveOrganization(editing, pinIntent: intent),
        saveOrganizationQuietly: saveOrganizationQuietly,
        tileDisplayPreference: tileDisplay,
        profileEmail: accountOverview?.email ?? profileView.cached?.email,
        profilePicture: accountOverview != null
            ? accountOverview.picture
            : profileView.cached?.picture,
        assignmentEnabled: widget.assignmentEnabled,
        entryEditEnabled: widget.entryEditEnabled,
        entryDomainsEnabled: widget.entryDomainsEnabled,
        controller: workspace,
        batchSlot: batchSlot,
        localWorkspaceCodes: widget.localWorkspaceCodes,
        takeColdRenewalDisplay: widget.takeColdRenewalDisplay,
        mayRetainLocalDisplay: widget.mayRetainLocalDisplay,
        batchPolicy: const BatchPolicy(
          maxEntries: int.fromEnvironment(
            'OTPANDA_BATCH_ENTRY_CAP',
            defaultValue: 10,
          ),
          maxTotalCodes: int.fromEnvironment(
            'OTPANDA_BATCH_CODE_BUDGET',
            defaultValue: 100,
          ),
          minPeriodSeconds: int.fromEnvironment(
            'OTPANDA_BATCH_MIN_PERIOD',
            defaultValue: 20,
          ),
          maxPeriodSeconds: 86400,
          maxWindowSeconds: 600,
          minRemainingMs: 1,
        ),
        clock: now,
        onSignedOut: () {
          bridge.clear();
          status = bridge.status;
        },
        onOpenAccount: openSettings,
        onCopyAssigned: workspace.copyAssigned,
        onCopyPrivate: workspace.copyPrivate,
      );
    }

    if (hostView.phase == 'restoring') {
      return Scaffold(
        appBar: AppBar(
          title: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Image.memory(
                ottyImage,
                width: 32,
                height: 32,
                semanticLabel: 'OTPanda',
              ),
              const SizedBox(width: 10),
              const Flexible(
                child: Text('OTPanda', overflow: TextOverflow.ellipsis),
              ),
            ],
          ),
        ),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('Restoring your session...'),
                const SizedBox(height: 16),
                OutlinedButton(
                  onPressed: () => run(() => bridge.start('restore')),
                  child: const Text('Continue session'),
                ),
              ],
            ),
          ),
        ),
      );
    }
    // A paused session degrades the settings page instead of replacing it:
    // the menu stays usable offline and the banner offers the manual restore.
    if (hostView.phase == 'session-paused') {
      return settingsScaffold(paused: true);
    }
    if (hostView.phase != 'restored') {
      return Scaffold(
        appBar: AppBar(
          title: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Image.memory(
                ottyImage,
                width: 32,
                height: 32,
                semanticLabel: 'OTPanda',
              ),
              const SizedBox(width: 10),
              const Flexible(
                child: Text('OTPanda', overflow: TextOverflow.ellipsis),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: widget.onNavigate == null
                  ? () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            const ClientHome(fictionalCatalog: true),
                      ),
                    )
                  : () => navigated('demo'),
              // At large text on a narrow screen the full label pushes the
              // title out of the app bar; the action stays, shorter.
              child: Text(
                MediaQuery.textScalerOf(context).scale(1) > 1.5 &&
                        MediaQuery.widthOf(context) < 480
                    ? 'Demo'
                    : 'Temporary demo',
                semanticsLabel: 'Temporary demo',
              ),
            ),
          ],
        ),
        body: _OperationFeedbackScope(
          container: _settingsProviders,
          builder: (feedback) => AuthEntry(
            bridge: bridge,
            status: hostView.phase,
            message: feedback.notice,
            busy: hostView.busy,
            onLostAccess: widget.onNavigate == null
                ? null
                : () => navigated('recovery'),
            onPhoneSignIn: switch (bridge) {
              final PhoneRequesterBridge b when b.phoneAvailable =>
                openPhoneSignIn,
              _ => null,
            },
            run: (action) => run(action),
          ),
        ),
      );
    }
    return settingsScaffold();
  }
}

/// Reads render feedback from the host without rebuilding its surrounding view.
/// A sibling can publish during build; schedule its repaint after that frame
/// without deferring or copying the command owner's synchronous state.
class _OperationFeedbackScope extends StatefulWidget {
  final ProviderContainer container;
  final Widget Function(AccountOperationFeedback) builder;

  const _OperationFeedbackScope({
    required this.container,
    required this.builder,
  });

  @override
  State<_OperationFeedbackScope> createState() =>
      _OperationFeedbackScopeState();
}

class _OperationFeedbackScopeState extends State<_OperationFeedbackScope> {
  late ProviderSubscription<AccountOperationFeedback> _subscription;
  bool _pending = false;

  void _listen() {
    _subscription = widget.container.listen(accountOperationFeedback, (_, _) {
      if (!mounted) return;
      if (SchedulerBinding.instance.schedulerPhase !=
          SchedulerPhase.persistentCallbacks) {
        setState(() {});
      } else if (!_pending) {
        _pending = true;
        scheduleMicrotask(() {
          _pending = false;
          if (mounted) setState(() {});
        });
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _listen();
  }

  @override
  void didUpdateWidget(covariant _OperationFeedbackScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.container, widget.container)) {
      _subscription.close();
      _listen();
    }
  }

  @override
  void dispose() {
    _subscription.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(_subscription.read());
}

/// Calls [onShown] once when it enters the tree and [onHidden] when it leaves.
class _WhenShown extends StatefulWidget {
  final VoidCallback onShown, onHidden;
  final Widget child;
  const _WhenShown({
    required this.onShown,
    required this.onHidden,
    required this.child,
  });
  @override
  State<_WhenShown> createState() => _WhenShownState();
}

class _WhenShownState extends State<_WhenShown> {
  late final VoidCallback hidden = widget.onHidden;
  bool shown = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      shown = true;
      widget.onShown();
    });
  }

  @override
  void dispose() {
    if (shown) hidden();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// The standard-colour Google "G", sized like the Material icons beside it.
class _GoogleMark extends StatelessWidget {
  const _GoogleMark();
  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: Image.memory(googleGImage, width: 24, height: 24),
  );
}
