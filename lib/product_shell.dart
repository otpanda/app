import 'account_security/listenable_projection.dart';
import 'adaptive_panel.dart';
import 'offline_totp/code_format.dart';
import 'otp_notice.dart';
import 'otp_error.dart';
import 'rule_action_dialog.dart';
import 'rules_capability.dart';

import 'dart:async';
import 'dart:math' as math;

import 'copy_hint.dart';
import 'display_settings_presentation.dart';
import 'tile_display_preference.dart';
import 'organization_contract.dart';
import 'account_sort.dart';
import 'codes/detail_presentation.dart';
import 'codes/generated_presentation.dart';
import 'codes/interaction_presentation.dart';
import 'codes/tag_dialog_presentation.dart';
import 'codes/time_presentation.dart';
import 'codes/workspace_presentation.dart';
import 'code_filter_row.dart';
import 'revealed_filter_list.dart';
import 'unassigned_context.dart';

import 'main_page_batch.dart';
import 'local_codes_display.dart';
import 'totp_batch_contract.dart';

import 'browser_session_contract.dart';
import 'assignment_dialog.dart';
import 'account_details_page.dart';
import 'detail_routes.dart';
import 'totp_enrollment.dart';
import 'transfer/import_review.dart';
import 'read_workspace_controller.dart';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart'
    show
        TargetPlatform,
        ValueListenable,
        defaultTargetPlatform,
        kIsWeb,
        setEquals;
import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, LogicalKeyboardKey;

import 'branding.dart';
import 'profile_header.dart';
import 'page_reload_stub.dart'
    if (dart.library.js_interop) 'page_reload_web.dart'
    as platform;
import 'app_theme.dart';
import 'refresh_bar.dart';
import 'service_logo.dart';
import 'session_contract.dart';

final _tagDialogEligibility = Provider<bool>((ref) => false);

/// Short-lived organization feedback, distinct from tag-recovery controls.
class CodesOrganizationNotice extends StatelessWidget {
  final String message;
  final bool isError;
  final VoidCallback? onDismiss;

  const CodesOrganizationNotice({
    super.key,
    required this.message,
    required this.isError,
    this.onDismiss,
  });

  @override
  Widget build(BuildContext context) => message.isEmpty
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.all(12),
          child: OtpError(
            message,
            key: const Key('organization-message'),
            notice: !isError,
            onDismiss: onDismiss,
          ),
        );
}

/// Read-only everyday shell for a signed-in account, backed by [CodeStore].
/// Loading, failure and a successfully loaded empty account are distinct
/// states. No fixture data is ever shown here. Mutations are not offered
/// until their endpoints exist.
class ProductShell extends StatefulWidget {
  final ImportSaver? importSaver;
  final Widget? pendingSignIns;
  final ValueChanged<Set<String>>? onShareEntries;

  /// Builds the sharing screen for the adaptive details panel. When set, the
  /// selection toolbar's Share opens it there - full screen on mobile, side
  /// panel on wider layouts - instead of calling [onShareEntries], which is
  /// the fallback for hosts without a panel builder.
  final Widget Function(Set<String> entryIds, VoidCallback close)?
  sharePanelBuilder;
  final String? navigation;
  final ValueChanged<String>? onNavigate;
  final ReadWorkspaceController controller;
  final OrganizationStore? organization;
  final VoidCallback? onOrganizationChanged;
  final Future<bool> Function(OrganizationStore source)? saveOrganization;
  final Future<bool> Function(OrganizationStore source, PinSaveIntent intent)?
  savePinOrganization;

  /// Saves one complete Tags dialog draft and classifies its outcome.
  final Future<TagSaveResult> Function(OrganizationStore source)?
  saveOrganizationQuietly;
  final bool showTileTags;
  final TileDisplayPreference? tileDisplayPreference;
  final bool organizationBusy;
  final ValueListenable<int>? tagDialogEpoch;
  final int organizationEpoch;
  final int Function()? readOrganizationEpoch;
  final bool tagCheckNeeded;
  final VoidCallback? onCheckTagChanges;

  /// A scoped host may supply its own reactive feedback view.
  final Widget? organizationNotice;
  final String organizationMessage;

  /// False for an outcome that is not a failure (shown as info).
  final bool organizationMessageIsError;
  final VoidCallback? onOrganizationMessageDismissed;
  final BatchPolicy? batchPolicy;
  final LocalCodesDisplay? localWorkspaceCodes;
  final TakeColdRenewalDisplay? takeColdRenewalDisplay;
  final bool Function()? mayRetainLocalDisplay;

  /// Holds the batch controller across this view being removed and rebuilt.
  final MainPageBatchSlot? batchSlot;
  final CopyHintStore? copyHintStore;

  /// Test seam: replaces the batch controller's monotonic and wall clocks.
  @visibleForTesting
  final int Function()? batchClock;
  final Future<void> Function(ReceivedCode) onCopyAssigned;
  final Future<void> Function(UnassignedCode) onCopyPrivate;
  final int Function() clock;
  final VoidCallback onSignedOut;
  final VoidCallback? onOpenAccount;
  final String? profileEmail, profilePicture;

  /// Offer "Assign" on private codes. Off unless the surface is a real
  /// account with the assignment ceremony mounted.
  final bool assignmentEnabled;

  /// Offer "Edit" on owned entries. Off until the rename/account routes are
  /// mounted and verified for the real account.
  final bool entryEditEnabled;
  final bool entryDomainsEnabled;

  /// Web headers retain branding; installed clients use space for search.
  /// One status card above the codes list (for example offline readiness).
  /// Matches the single status card pattern in Settings; null when nothing
  /// applies.
  final Widget? statusCard;

  final bool showHeaderBrand;

  /// Pull-down action on the web: reload the whole page. Null on native
  /// clients, which refresh their data in place instead.
  final Future<void> Function()? pageReload;

  /// A native load's fixed use-frequency input. Other sort keys, pins and
  /// tags keep their own live behavior. Null retains the organization source.
  final Map<String, double>? frequencyScores;

  const ProductShell({
    super.key,
    required this.controller,
    this.importSaver,
    this.pendingSignIns,
    this.onShareEntries,
    this.sharePanelBuilder,
    this.navigation,
    this.onNavigate,
    this.organization,
    this.frequencyScores,
    this.onOrganizationChanged,
    this.saveOrganization,
    this.savePinOrganization,
    this.saveOrganizationQuietly,
    this.showTileTags = false,
    this.tileDisplayPreference,
    this.organizationBusy = false,
    this.tagDialogEpoch,
    this.organizationEpoch = 0,
    this.readOrganizationEpoch,
    this.tagCheckNeeded = false,
    this.onCheckTagChanges,
    this.organizationNotice,
    this.organizationMessage = '',
    this.organizationMessageIsError = true,
    this.onOrganizationMessageDismissed,
    this.copyHintStore,
    this.batchPolicy,
    this.localWorkspaceCodes,
    this.takeColdRenewalDisplay,
    this.mayRetainLocalDisplay,
    this.batchSlot,
    this.batchClock,
    required this.onCopyAssigned,
    required this.onCopyPrivate,
    required this.clock,
    required this.onSignedOut,
    this.statusCard,
    this.onOpenAccount,
    this.profileEmail,
    this.profilePicture,
    this.assignmentEnabled = false,
    this.entryEditEnabled = false,
    this.entryDomainsEnabled = false,
    this.showHeaderBrand = kIsWeb,
    this.pageReload = platform.pageReload,
  });
  @override
  State<ProductShell> createState() => _ProductShellState();
}

typedef _LocalProof = ({
  ReceivedCode code,
  bool Function() current,
  bool Function() present,
});

class _LocalPeriod {
  _LocalPeriod(ReceivedCode code, this.present)
    : period = code.expiresAt - code.receivedAt,
      digits = code.value.length;
  int period, digits;
  int? attempted;
  bool Function() present;
  bool checkingCopy = false;
  _LocalProof? active, next;
  int get lead => math.min(localPrecomputeLeadMs, period - 1);
  int upcoming(int now) {
    final start = (now ~/ period) * period;
    // A delayed timer may miss the precompute lead. Make a first attempt for
    // the new period on arrival, but never retry a failed period here.
    if (active == null && next == null && attempted != start) return start;
    return start + period;
  }
}

class _ProductShellState extends State<ProductShell>
    with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Reconcile identity and authorized entries before the first resume
      // frame: a post-frame sync queued while hidden cannot have run, and
      // retained codes must not render even one frame against a stale owner
      // or entry set.
      syncBatch();
      batch?.foreground(true);
    } else {
      batch?.foreground(false);
      _localPeriodTimer?.cancel();
      if (_localDisplayOwner == null) {
        _clearLocalPeriods();
      } else {
        // Keep previously checked glyphs, but reject any in-flight generation
        // or clipboard request that spans a loss of focus.
        _localReadGeneration++;
        // A scheduled read retired by blur never settled this period. Let
        // the next foreground make one fresh attempt after the old read ends.
        // Leave earlier failures and already accepted periods alone.
        final interrupted = _pendingLocalPeriodTargets;
        _pendingLocalPeriodTargets = null;
        if (interrupted != null) {
          for (final e in interrupted.entries) {
            if (e.key.attempted == e.value) e.key.attempted = null;
          }
        }
        // A revoked foreground copy did not disprove the existing code. Its
        // late answer cannot alter the retained presentation or write a copy.
        for (final slot in _localPeriods.values) {
          slot.checkingCopy = false;
        }
      }
    }
    _generatedTiles.changed();
    queueBatchSelection();
  }

  static const _localReadTimeout = Duration(seconds: 2);
  final _localPeriods = <String, _LocalPeriod>{};
  Future<LocalDisplayResult?>? _localReadInFlight;
  Map<_LocalPeriod, int>? _pendingLocalPeriodTargets;
  final _localReadClock = Stopwatch()..start();
  int _nextInitialLocalAttempt = 0;
  int? _lastLocalWall;
  String? _localPeriodOwner;
  Timer? _localPeriodTimer;

  int get _localTick =>
      widget.batchClock?.call() ?? _localReadClock.elapsedMilliseconds;
  int _localReadGeneration = 0;
  bool get _foreground =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  String? get _localDisplayOwner {
    final c = widget.controller;
    final allowed =
        _foreground ||
        (WidgetsBinding.instance.lifecycleState != AppLifecycleState.detached &&
            (widget.mayRetainLocalDisplay?.call() ?? false));
    return widget.localWorkspaceCodes != null &&
            allowed &&
            c.signedIn &&
            c.hasLoaded &&
            !c.suspended
        ? c.store.ownerId
        : null;
  }

  String? get _localOwner => _foreground ? _localDisplayOwner : null;

  void _clearLocalPeriods() {
    _localPeriodTimer?.cancel();
    _localPeriods.clear();
    _pendingLocalPeriodTargets = null;
    _localPeriodOwner = null;
    _lastLocalWall = null;
    _nextInitialLocalAttempt = 0;
    _localReadGeneration++;
  }

  bool _eligibleLocalTile(ManagedEntry entry, ReceivedCode code) =>
      entry.id == code.entryId &&
      entry.manage &&
      entry.totp &&
      (entry.expectedDigits == null ||
          entry.expectedDigits == code.value.length) &&
      code.active(widget.clock());

  _LocalProof? _localTile(ManagedEntry entry) {
    final slot = _localPeriods[entry.id];
    if (_localDisplayOwner == null ||
        _localPeriodOwner != _localDisplayOwner ||
        widget.clock() < (_lastLocalWall ?? 0) ||
        slot == null ||
        slot.checkingCopy ||
        !slot.present()) {
      return null;
    }
    for (final proof in [slot.next, slot.active]) {
      if (proof != null &&
          proof.present() &&
          _eligibleLocalTile(entry, proof.code)) {
        return proof;
      }
    }
    return null;
  }

  // Native entries never use a mixed-batch local period as a display or
  // clipboard fallback. An API-only entry keeps the existing server gates.
  bool get _serverOnlyBatchTiles => widget.localWorkspaceCodes != null;
  Object _generatedBinding = Object();
  late final _generatedTiles = GeneratedTilesSource(_readGeneratedTiles);

  GeneratedTilesView _readGeneratedTiles(CodesWorkspaceView workspace) {
    final owner = workspace.data.ownerId;
    if (owner == null ||
        owner != widget.controller.store.ownerId ||
        !widget.controller.signedIn) {
      return const {};
    }
    // Do not impose the bearer expiry on an independently admitted native
    // period. The batch controller applies its own clock and online gates.
    final activeBatch = batch?.owner == owner ? batch : null;
    final displayOwner = _localDisplayOwner;
    final localCopy = _localOwner == owner;
    final localPeriods = _localPeriodOwner == displayOwner;
    return {
      for (final entry in workspace.data.entries)
        if (entry.totp)
          entry.id: _readGeneratedTile(
            entry,
            activeBatch,
            localPeriods,
            localCopy,
          ),
    };
  }

  GeneratedCodeTileView _readGeneratedTile(
    ManagedEntry entry,
    MainPageBatchController? activeBatch,
    bool localPeriods,
    bool localCopy,
  ) {
    final local = _localTile(entry)?.code;
    final server = localPeriods && _localPeriods[entry.id]?.present() == true
        ? null
        : activeBatch?.tileCurrent(entry.id, serverOnly: _serverOnlyBatchTiles);
    final expectedDigits = entry.expectedDigits;
    final validShape =
        server == null ||
        expectedDigits == null ||
        server.value.length == expectedDigits;
    return GeneratedCodeTileView(
      local: local,
      batch: validShape ? server : null,
      localCopyAvailable: localCopy,
      awaitingBoundary: activeBatch?.awaitingBoundary(entry.id) ?? false,
      expectedDigits: expectedDigits ?? activeBatch?.expectedDigits(entry.id),
    );
  }

  Future<LocalDisplayResult?> _readWorkspaceLocal(
    LocalCodesDisplay read,
    String owner, {
    Map<String, int>? periodStarts,
    Duration timeout = _localReadTimeout,
  }) {
    late final Future<LocalDisplayResult?> attempt;
    attempt = Future.sync(() => read(owner, periodStarts: periodStarts))
        .whenComplete(() {
          if (identical(_localReadInFlight, attempt)) _localReadInFlight = null;
        });
    _localReadInFlight = attempt;
    return attempt.timeout(timeout);
  }

  void _scheduleLocalPeriods() {
    _localPeriodTimer?.cancel();
    if (!mounted || _localOwner == null) return;
    final now = widget.clock();
    int? delay;
    void scheduleAt(int remaining) {
      if (delay == null || remaining < delay!) delay = remaining;
    }

    for (final slot in _localPeriods.values) {
      if (!slot.present()) continue;
      for (final proof in [slot.active, slot.next]) {
        if (proof != null) {
          if (proof.code.receivedAt > now) {
            scheduleAt(proof.code.receivedAt - now);
          }
          if (proof.code.expiresAt > now) {
            scheduleAt(proof.code.expiresAt - now);
          }
        }
      }
      if (_localReadInFlight == null && !slot.checkingCopy) {
        final start = slot.upcoming(now);
        if (start != slot.attempted) {
          scheduleAt(math.max(0, start - now - slot.lead));
        }
      }
    }
    if (delay case final int ms) {
      _localPeriodTimer = Timer(Duration(milliseconds: ms), () {
        if (mounted) unawaited(_refreshWorkspaceLocal());
      });
    }
  }

  Future<void> _refreshWorkspaceLocal() async {
    if (!mounted) return;
    final owner = _localOwner, read = widget.localWorkspaceCodes;
    if (owner == null || read == null) return;
    final now = widget.clock();
    if (owner != _localPeriodOwner || now < (_lastLocalWall ?? 0)) {
      _clearLocalPeriods();
      _localPeriodOwner = owner;
    }
    _lastLocalWall = now;
    _discardKnownInvalidLocalPeriods();
    for (final slot in _localPeriods.values) {
      if (slot.active != null && now >= slot.active!.code.expiresAt) {
        slot.active = null;
      }
      final next = slot.next;
      if (next != null && now >= next.code.receivedAt) {
        slot.next = null;
        if (next.present() && next.code.active(now)) slot.active = next;
      }
    }
    _localDisplayChanged();
    final initial = _localPeriods.isEmpty;
    final targets = {
      for (final e in _localPeriods.entries)
        if (!e.value.checkingCopy &&
            e.value.upcoming(now) != e.value.attempted &&
            e.value.upcoming(now) - now <= e.value.lead)
          e.key: e.value.upcoming(now),
    };
    if (_localReadInFlight != null ||
        (initial ? _localTick < _nextInitialLocalAttempt : targets.isEmpty)) {
      _scheduleLocalPeriods();
      return;
    }
    if (initial) _nextInitialLocalAttempt = _localTick + 3000;
    final attempted = <_LocalPeriod, int>{
      for (final e in targets.entries) _localPeriods[e.key]!: e.value,
    };
    for (final e in attempted.entries) {
      e.key.attempted = e.value;
    }
    _pendingLocalPeriodTargets = attempted;
    final generation = _localReadGeneration;
    LocalDisplayResult? answer;
    try {
      final pending = _readWorkspaceLocal(
        read,
        owner,
        periodStarts: initial ? null : targets,
      );
      _scheduleLocalPeriods();
      answer = await pending;
    } catch (_) {
      // Keep the already verified period, but never publish digits for a
      // period whose generation failed or timed out.
    } finally {
      if (identical(_pendingLocalPeriodTargets, attempted)) {
        _pendingLocalPeriodTargets = null;
      }
    }
    if (!mounted ||
        generation != _localReadGeneration ||
        _localOwner != owner) {
      return;
    }
    if (answer != null && answer.current() && widget.clock() >= now) {
      for (final id in answer.invalidated) {
        _localPeriods.remove(id);
      }
      for (final code in answer.codes) {
        if (!initial && targets[code.entryId] != code.receivedAt) continue;
        _acceptLocalCode(code, answer.current, answer.present);
      }
    }
    _localDisplayChanged();
    _scheduleLocalPeriods();
  }

  void _discardKnownInvalidLocalPeriods() {
    if (_localPeriods.isEmpty) return;
    final entries = {for (final e in widget.controller.store.entries) e.id: e};
    _localPeriods.removeWhere((id, slot) {
      final e = entries[id];
      return !slot.present() ||
          e == null ||
          !e.manage ||
          !e.totp ||
          (e.expectedDigits != null && e.expectedDigits != slot.digits);
    });
  }

  void _acceptLocalCode(
    ReceivedCode code,
    bool Function() current,
    bool Function() present,
  ) {
    final now = widget.clock();
    final entry = widget.controller.store.entries
        .where((e) => e.id == code.entryId)
        .firstOrNull;
    if (entry == null ||
        !entry.manage ||
        !entry.totp ||
        (entry.expectedDigits != null &&
            entry.expectedDigits != code.value.length) ||
        now >= code.expiresAt ||
        !current()) {
      return;
    }
    final slot = _localPeriods.putIfAbsent(
      code.entryId,
      () => _LocalPeriod(code, present),
    );
    final proof = (code: code, current: current, present: present);
    slot
      ..present = present
      ..period = code.expiresAt - code.receivedAt
      ..digits = code.value.length;
    if (code.active(now)) {
      slot.active = proof;
    } else {
      slot.next = proof;
    }
  }

  void _takeColdRenewalDisplay() {
    final owner = _localOwner;
    if (owner == null) return;
    final fresh = widget.takeColdRenewalDisplay?.call(owner);
    if (fresh == null || !fresh.current() || !fresh.present()) return;
    _clearLocalPeriods();
    _localPeriodOwner = owner;
    _lastLocalWall = widget.clock();
    for (final code in fresh.codes) {
      if (!fresh.invalidated.contains(code.entryId)) {
        _acceptLocalCode(code, fresh.current, fresh.present);
      }
    }
    _scheduleLocalPeriods();
  }

  void _localDisplayChanged() {
    queueBatchSelection();
    // A native completion or copy-mask must invalidate the rendered frame
    // before the next paint. The pulse carries no data or authority.
    _codesProviders.read(codesGeneratedDisplayPulse.notifier).changed();
  }

  bool _copyWaitingForLocal = false;

  Future<bool> _copyWorkspaceLocal(
    ManagedEntry entry,
    _LocalProof displayed,
  ) async {
    final owner = _localOwner, read = widget.localWorkspaceCodes;
    final shown = displayed.code;
    final generation = _localReadGeneration;
    final slot = _localPeriods[shown.entryId];
    if (owner == null ||
        read == null ||
        slot == null ||
        _localTile(entry) != displayed ||
        _copyWaitingForLocal) {
      return false;
    }
    final deadline = _localTick + _localReadTimeout.inMilliseconds;
    Duration remaining() => Duration(
      milliseconds: math.min(
        deadline - _localTick,
        shown.expiresAt - widget.clock(),
      ),
    );
    bool sameScope() =>
        mounted &&
        generation == _localReadGeneration &&
        _localOwner == owner &&
        identical(_localPeriods[shown.entryId], slot) &&
        displayed.current() &&
        remaining() > Duration.zero;
    _copyWaitingForLocal = true;
    try {
      final pending = _localReadInFlight;
      if (pending != null) {
        // A scheduled read is never a substitute for a new, post-tap read.
        await pending.timeout(remaining());
      }
      if (!sameScope() ||
          _localReadInFlight != null ||
          _localTile(entry) != displayed) {
        return false;
      }
      slot.checkingCopy = true;
      _localDisplayChanged();
      final answer = await _readWorkspaceLocal(
        read,
        owner,
        periodStarts: {shown.entryId: shown.receivedAt},
        timeout: remaining(),
      );
      if (!sameScope() || answer == null || !answer.current()) return false;
      final latest = widget.controller.store.entries
          .where((e) => e.id == shown.entryId)
          .firstOrNull;
      final verified = answer.codes
          .where(
            (c) =>
                latest != null &&
                _eligibleLocalTile(latest, c) &&
                c.receivedAt == shown.receivedAt &&
                c.value == shown.value,
          )
          .firstOrNull;
      if (verified == null) return false;
      _acceptLocalCode(verified, answer.current, answer.present);
      await Clipboard.setData(ClipboardData(text: shown.value));
      return true;
    } catch (_) {
      return false;
    } finally {
      _copyWaitingForLocal = false;
      if (slot.checkingCopy && identical(_localPeriods[shown.entryId], slot)) {
        slot.checkingCopy = false;
        if (slot.active == displayed) {
          // A failed copy-time check must not leave its old proof visible.
          slot.active = null;
          slot.next = null;
        }
        if (mounted) {
          _localDisplayChanged();
          _scheduleLocalPeriods();
        }
      }
    }
  }

  bool get _canAddTotp =>
      widget.controller.bridge is TotpManagementBridge &&
      (widget.controller.bridge is! TotpCreationCapability ||
          (widget.controller.bridge as TotpCreationCapability).canAddTotp);
  CodesDetails get _details => _codesProviders.read(codesDetails.notifier);
  void _syncDetails() {
    final c = widget.controller;
    _details.sync(
      widget.navigation,
      c,
      c.signedIn && c.hasLoaded ? c.store.ownerId : null,
    );
  }

  void openDetails(String route) {
    // One side panel at a time: opening details replaces an open panel.
    AdaptivePanelScope.maybeOf(context, listen: false)?.close();
    final c = widget.controller;
    final navigate = widget.onNavigate;
    _details.open(route, c, c.store.ownerId, controlled: navigate != null);
    navigate?.call(route);
  }

  /// One side panel at a time: a docking flow replaces the open details.
  void closeDetailsForPanel() {
    if (!mounted) return;
    if (_codesProviders.read(codesDetails).route != null) {
      closeDetails(refresh: false);
    }
  }

  void closeDetails({bool refresh = true}) {
    if (refresh) widget.controller.refreshAfterMutation();
    if (widget.onNavigate != null) {
      _details.cancelPendingOpen();
      widget.onNavigate!('codes');
    } else {
      _details.closeLocal(widget.navigation);
    }
  }

  final _codesProviders = ProviderContainer();

  /// Freeze what the user was shown when a confirmation or picker opened.
  /// The command still revalidates against live controller state after it closes.
  List<ManagedEntry> _dialogEntries(ReadWorkspaceController controller) =>
      _codesProviders.read(codesWorkspace(controller)).data.entries;
  CodesInteraction get _interaction =>
      _codesProviders.read(codesInteraction.notifier);
  CodesInteractionView get _interactionView =>
      _codesProviders.read(codesInteraction);
  String get query => _interactionView.query;
  AccountSort get accountSort => _interactionView.sort;
  Set<String> get filters => _interactionView.filters;
  Set<String> get selectedAccounts => _interactionView.selectedAccounts;
  final searchController = TextEditingController();

  void _bindInteraction() {
    final controller = widget.controller;
    if (_interaction.bind(controller, controller.store.ownerId)) {
      searchController.clear();
    }
  }

  /// Search only filters Codes and Entries.
  bool get searchable => true;

  void clearSearch() {
    _interaction.search('');
    searchController.clear();
  }

  /// Codes that arrived this recently sit on top, highlighted.
  static const freshForMs = 120000;
  Timer? freshTimer;
  late CopyHintStore _copyHintStore;
  bool _showCopyButton = false;
  Timer? _boundaryTimer;
  void scheduleBoundaryRepaint() {
    _boundaryTimer?.cancel();
    final delay = batch?.nextBoundaryDelayMs;
    if (delay != null) {
      _boundaryTimer = Timer(Duration(milliseconds: delay), () {
        if (mounted) batch?.tick();
      });
    }
  }

  bool _showsCopied(String? id) =>
      id != null && _interactionView.copy.copiedTile == id;

  void dismissCopyTutorial() {
    _interaction.dismissCopyTutorial();
    unawaited(_copyHintStore.markCopied().catchError((Object _) {}));
  }

  bool hasCopyableCard(
    CodeStoreView view,
    GeneratedTilesView generatedTiles,
    int now,
  ) {
    final c = widget.controller;
    final private = view.visibleUnassigned(now).any(c.canCopyPrivate);
    final q = query.trim().toLowerCase();
    if (q.isEmpty && private) return true;
    final codes = {
      for (final code in view.visibleCodes(now)) code.entryId: code,
    };
    return view.entries.any((e) {
      if (!'${e.service} ${e.account}'.toLowerCase().contains(q)) return false;
      if (e.totp) {
        final tile = generatedTiles[e.id];
        return (tile?.local?.active(now) ?? false) ||
            (tile?.batch?.copyable ?? false);
      }
      final code = codes[e.id];
      return code != null && c.canCopyAssigned(code);
    });
  }

  Widget copyTutorial() => Container(
    key: const Key('copy-tutorial-banner'),
    margin: const EdgeInsets.only(bottom: 16),
    padding: const EdgeInsets.fromLTRB(16, 14, 6, 16),
    decoration: BoxDecoration(
      color: context.pal.arrival,
      borderRadius: BorderRadius.circular(18),
      border: Border.all(color: context.pal.arrivalBorder, width: 1.5),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color: context.pal.brand,
            borderRadius: BorderRadius.circular(13),
          ),
          child: Icon(
            Icons.touch_app_outlined,
            color: context.pal.onBrand,
            size: 26,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Tap a card to copy',
                style: TextStyle(
                  fontSize: 19,
                  height: 1.15,
                  fontWeight: FontWeight.w800,
                  color: context.pal.arrivalInk,
                ),
              ),
              SizedBox(height: 7),
              Text(
                'Tap anywhere on a code card below, then paste it where you need it.',
                style: TextStyle(
                  fontSize: 14,
                  height: 1.4,
                  color: context.pal.arrivalInk,
                ),
              ),
            ],
          ),
        ),
        IconButton(
          key: const Key('dismiss-copy-tutorial'),
          tooltip: 'Dismiss copy tutorial',
          onPressed: dismissCopyTutorial,
          icon: Icon(Icons.close, size: 20, color: context.pal.arrivalInk),
        ),
      ],
    ),
  );

  Future<void> copyTile(String id, Future<bool> Function() copy) async {
    final controller = widget.controller;
    final scope = _interaction.capture();
    try {
      if (!await copy() ||
          !mounted ||
          !identical(controller, widget.controller) ||
          !scope()) {
        return;
      }
      final parts = id.split('/');
      final entryId =
          parts.length > 1 && (parts.first == 'entry' || parts.first == 'totp')
          ? parts[1]
          : null;
      if (entryId != null) {
        _interaction.used(entryId, widget.clock());
        final bridge = widget.controller.bridge;
        {
          unawaited(
            bridge
                .copied(entryId, widget.clock())
                .then((_) {})
                .catchError((Object _) {}),
          );
        }
      }
      _interaction.copied(id);
      unawaited(
        _copyHintStore.markCopied().catchError((Object _) {
          /* Session dismissal still holds if storage is unavailable. */
        }),
      );
    } catch (_) {
      if (mounted) {
        OtpNotices.of(context)
            .show('Could not copy code.', severity: OtpNoticeSeverity.error);
      }
    }
  }

  bool hadFresh = false;
  MainPageBatchController? batch;
  final _batchKeys = <String, GlobalKey>{};
  final _batchScroll = ScrollController();
  bool _batchSelectionQueued = false;
  void queueBatchSelection() {
    if (_batchSelectionQueued) return;
    _batchSelectionQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _batchSelectionQueued = false;
      if (mounted) syncBatch();
    });
  }

  int _batchRevision = -1;
  void syncBatch() {
    final b = batch;
    if (b == null) return;
    if (!widget.controller.signedIn ||
        !widget.controller.hasLoaded ||
        widget.controller.store.sessionExpired(widget.clock())) {
      b.invalidate();
      return;
    }
    final validIds = widget.controller.store.entries
        .where((e) => e.totp)
        .map((e) => e.id)
        .toSet();
    if (_batchRevision != widget.controller.publishedRevision) {
      _batchRevision = widget.controller.publishedRevision;
      final owner = widget.controller.store.ownerId;
      if (owner == null || owner != b.owner) {
        b.invalidate();
      }
      final changed = {
        for (final e in widget.controller.store.entries.where((e) => e.totp))
          if (e.expectedDigits != null &&
              b.expectedDigits(e.id) != null &&
              e.expectedDigits != b.expectedDigits(e.id))
            e.id,
      };
      b.retainAuthorized(validIds, changed: changed);
      b.owner = owner;
    }
    _batchKeys.removeWhere((id, _) => !validIds.contains(id));
    final q = query.trim().toLowerCase();
    final localIds = {
      if (_localOwner != null && _localOwner == _localPeriodOwner)
        for (final e in _localPeriods.entries)
          if (e.value.present()) e.key: e.value.digits,
    };
    final ids = [
      for (final e in widget.controller.store.entries)
        if (e.totp &&
            ('${e.service} ${e.account}'.toLowerCase().contains(q)) &&
            (!e.manage ||
                localIds[e.id] == null ||
                (e.expectedDigits != null &&
                    e.expectedDigits != localIds[e.id])))
          e.id,
    ];
    final height = MediaQuery.sizeOf(context).height;
    double distance(String id) {
      final r = _batchKeys[id]?.currentContext?.findRenderObject();
      if (r is! RenderBox || !r.hasSize) return double.infinity;
      final y = r.localToGlobal(Offset.zero).dy;
      return y < 0
          ? -y
          : y > height
          ? y - height
          : 0;
    }

    ids.sort((a, b) => distance(a).compareTo(distance(b)));
    // Nearest first: what is on screen, then what is next to the viewport.
    final onScreen = ids.where((id) => distance(id) == 0).toSet();
    final laidOut = ids.any((id) => distance(id).isFinite);
    b.select(ids, onScreen: laidOut ? onScreen : null);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _bindInteraction();
    _syncDetails();
    _copyHintStore = widget.copyHintStore ?? createCopyHintStore();
    _copyHintStore
        .copiedBefore()
        .then((seen) {
          if (mounted) _interaction.copyPreferenceLoaded(seen: seen);
        })
        .catchError((Object _) {
          /* Preference unavailable: no repeated hint. */
        });
    widget.controller.addListener(changed);
    _batchScroll.addListener(queueBatchSelection);
    _takeColdRenewalDisplay();
    final policy = widget.batchPolicy, bridge = widget.controller.bridge;
    if (policy != null && bridge is TotpBatchBridge) {
      bool isActive() =>
          widget.controller.signedIn &&
          !widget.controller.suspended &&
          !widget.controller.store.sessionExpired(widget.clock());
      final held = widget.batchSlot?.controller;
      if (held != null && identical(held.bridge, bridge)) {
        batch = held
          ..active = isActive
          ..addListener(changed);
      } else {
        held?.dispose();
        batch = MainPageBatchController(
          bridge: bridge as TotpBatchBridge,
          policy: policy,
          wallMilliseconds: widget.batchClock == null
              ? null
              : () => 1000000 + widget.batchClock!(),
          monotonicMilliseconds: widget.batchClock,
          active: isActive,
        )..addListener(changed);
        widget.batchSlot?.controller = batch;
      }
      queueBatchSelection();
    }
    // Lets the highlight fade on its own without any refresh.
    freshTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      queueBatchSelection();
      batch?.tick();
      unawaited(_refreshWorkspaceLocal());
      if (mounted && (hadFresh || batch != null || _localPeriods.isNotEmpty)) {
        _codesProviders.read(codesDisplayPulse.notifier).tick();
      }
    });
  }

  @override
  void didUpdateWidget(covariant ProductShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    _generatedBinding = Object();
    final changedController = !identical(
      widget.controller,
      oldWidget.controller,
    );
    if (changedController) {
      oldWidget.controller.removeListener(changed);
      widget.controller.addListener(changed);
    }
    if (changedController ||
        (_localPeriodOwner != null &&
            _localPeriodOwner != _localDisplayOwner)) {
      _clearLocalPeriods();
    } else {
      _discardKnownInvalidLocalPeriods();
    }
    _takeColdRenewalDisplay();
    _bindInteraction();
    _syncDetails();
  }

  void changed() {
    _bindInteraction();
    _syncDetails();
    if (_localDisplayOwner == null ||
        (_localPeriodOwner != null &&
            _localPeriodOwner != _localDisplayOwner)) {
      _clearLocalPeriods();
    } else {
      _discardKnownInvalidLocalPeriods();
    }
    scheduleBoundaryRepaint();
    queueBatchSelection();
    _generatedTiles.changed();
  }

  @override
  void dispose() {
    freshTimer?.cancel();
    _localPeriodTimer?.cancel();
    _boundaryTimer?.cancel();
    _batchScroll.dispose();
    batch?.removeListener(changed);
    if (widget.batchSlot == null) batch?.dispose();
    widget.controller.removeListener(changed);
    searchController.dispose();
    _codesProviders.dispose();
    _generatedTiles.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> refresh() => widget.controller.refresh();

  String spaced(String c) => spacedCode(c);

  Widget avatar(String name, [String? serviceId, String? issuer]) =>
      ServiceAvatar(
        service: name,
        serviceId: serviceId,
        issuer: issuer,
        color: context.pal.avatarFor(name),
        ink: context.pal.avatarInk,
      );

  Widget codeSlot(Widget child) => ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: 160),
    child: FittedBox(fit: BoxFit.scaleDown, child: child),
  );

  Widget codeTile(
    String title,
    String sub,
    String? code, [
    Future<bool> Function()? onCopy,
    bool showCodeStatus = true,
    bool fresh = false,
    Widget? trailing,
    String? serviceId,
    String? issuer,
    int? remainingMs,
    int? periodMs,
    Object? barId,
    bool renewing = false,
    String? copyId,
    bool expired = false,
    bool early = false,
    int? expectedDigits,
    Widget? below,
    Widget? leading,
    bool pin = false,
    VoidCallback? onHold,
    VoidCallback? onSelect,
    bool selected = false,
    bool reserveRefreshBar = false,
  ]) => Card(
    clipBehavior: Clip.antiAlias,
    key: fresh ? Key('fresh-$title-${code ?? ''}') : null,
    color: selected ? context.pal.fresh : (fresh ? context.pal.fresh : null),
    shape: fresh || selected
        ? RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: context.pal.accent, width: 1.2),
          )
        : null,
    child: InkWell(
      onLongPress: onHold,
      onTap:
          onSelect ??
          (code != null && onCopy != null && copyId != null
              ? () => copyTile(copyId, onCopy)
              : null),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Stack(
            children: [
              Padding(
                padding: const EdgeInsets.all(8),
                child: SizedBox(
                  height: 40 * MediaQuery.textScalerOf(context).scale(14) / 14,
                  child: Row(
                    children: [
                      ?leading,
                      avatar(title, serviceId, issuer),
                      const SizedBox(width: 11),
                      Expanded(
                        // A one-field account shows the field it has as the
                        // title (an account-only entry promotes its account),
                        // centered against the fixed-height row: an uncentered
                        // single line sat at the top of the tile (#364).
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          // Center only the one-line case; two-line tiles keep
                          // their long-standing top alignment (and goldens).
                          mainAxisAlignment:
                              !(title.isNotEmpty && sub.isNotEmpty)
                              ? MainAxisAlignment.center
                              : MainAxisAlignment.start,
                          children: [
                            Text(
                              title.isNotEmpty ? title : sub,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 14,
                              ),
                            ),
                            if (title.isNotEmpty && sub.isNotEmpty)
                              Text(
                                sub,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: context.pal.muted,
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (pin)
                        Padding(
                          padding: EdgeInsets.only(left: 4),
                          child: Icon(
                            Icons.push_pin,
                            size: 14,
                            color: context.pal.accent,
                          ),
                        ),
                      if (code != null) ...[
                        const SizedBox(width: 6),
                        Flexible(
                          flex:
                              _showCopyButton &&
                                  MediaQuery.sizeOf(context).width < 760
                              ? 1
                              : 0,
                          child: codeSlot(
                            Stack(
                              clipBehavior: Clip.none,
                              alignment: Alignment.center,
                              children: [
                                Opacity(
                                  opacity: _showsCopied(copyId)
                                      ? 0
                                      : (expired ? 0.45 : 1),
                                  child: Text(
                                    spaced(code),
                                    style: TextStyle(
                                      fontFamily: 'CodeMono',
                                      fontFeatures: [
                                        FontFeature.tabularFigures(),
                                      ],
                                      fontSize: 22,
                                      fontWeight: FontWeight.w600,
                                      color: expired
                                          ? context.pal.muted
                                          : context.pal.ink,
                                    ),
                                  ),
                                ),
                                if (expired)
                                  Positioned(
                                    left: 0,
                                    right: 0,
                                    bottom: -10,
                                    child: Align(
                                      alignment: Alignment.bottomCenter,
                                      child: Text(
                                        'Updating',
                                        style: TextStyle(
                                          fontSize: 9,
                                          color: context.pal.muted,
                                        ),
                                      ),
                                    ),
                                  ),
                                if (_showsCopied(copyId))
                                  Semantics(
                                    liveRegion: true,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.check,
                                          size: 16,
                                          color: context.pal.accent,
                                        ),
                                        SizedBox(width: 4),
                                        Text(
                                          'Copied',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: context.pal.accent,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ] else if (showCodeStatus) ...[
                        const SizedBox(width: 12),
                        SizedBox(
                          height: 48,
                          child: Center(
                            child: codeSlot(
                              Text(
                                // Grouped like the real digits for this
                                // entry, so the placeholder holds the space
                                // the code will take (#366).
                                spaced('-' * (expectedDigits ?? 6)),
                                semanticsLabel: renewing
                                    ? 'Updating code'
                                    : 'No active code',
                                style: TextStyle(
                                  fontFamily: 'CodeMono',
                                  fontSize: 22,
                                  fontWeight: FontWeight.w600,
                                  color: context.pal.muted,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                      if (_showCopyButton &&
                          code != null &&
                          onCopy != null &&
                          copyId != null) ...[
                        const SizedBox(width: 8),
                        IconButton(
                          key: ValueKey('copy-button-$copyId'),
                          tooltip: early
                              ? 'Copy next code to clipboard'
                              : 'Copy code to clipboard',
                          onPressed: () => copyTile(copyId, onCopy),
                          icon: const Icon(Icons.copy_outlined, size: 20),
                        ),
                      ],
                      if (trailing != null) ...[
                        const SizedBox(width: 4),
                        trailing,
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
          ?below,
          if (remainingMs != null && periodMs != null && code != null)
            RefreshBar(
              key: ValueKey(barId ?? 'refresh-$title'),
              remainingMs: remainingMs,
              periodMs: periodMs,
            )
          else if (reserveRefreshBar)
            const SizedBox(height: RefreshBar.height),
        ],
      ),
    ),
  );

  Future<void> ruleFromReview(UnassignedContext review) async {
    final b = widget.controller.bridge;
    if (b is! RuleBridge ||
        !widget.controller.signedIn ||
        !review.retained(widget.clock())) {
      return;
    }
    final owned = _dialogEntries(widget.controller)
        .where((e) => e.manage)
        .toList();
    final entry = await showDialog<ManagedEntry>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('Choose an owned account'),
        children: [
          for (final e in owned)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, e),
              child: Text(
                '${e.service}${e.account.isEmpty ? '' : ' · ${e.account}'}',
              ),
            ),
        ],
      ),
    );
    if (entry == null || !mounted || !review.retained(widget.clock())) return;
    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => RuleActionDialog(
        bridge: b as RuleBridge,
        target: {
          'operation': 'review',
          'contextId': review.contextId,
          'entryId': entry.id,
        },
      ),
    );
    if (mounted) widget.controller.refreshAfterMutation();
  }

  void contextDetails(UnassignedContext review) =>
      openDetails(unassignedDetailRoute(review.sourceId, review.eventId));

  Widget reviewTile(
    UnassignedContext review,
    List<UnassignedCode> codes,
    int now, {
    bool arrival = false,
  }) {
    UnassignedCode? live;
    for (final code in codes) {
      if (code.sourceId == review.sourceId &&
          code.eventId == review.eventId &&
          code.active(now)) {
        live = code;
      }
    }
    final code = live;
    return codeTile(
      review.sender,
      review.sourceLabel,
      code?.value,
      code == null
          ? null
          : () async {
              if (!widget.controller.canCopyPrivate(code)) return false;
              await widget.onCopyPrivate(code);
              return true;
            },
      true,
      arrival,
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Details',
            onPressed: () => contextDetails(review),
            icon: const Icon(Icons.info_outline),
          ),
          if (code != null &&
              widget.assignmentEnabled &&
              widget.controller.bridge is AssignmentBridge)
            IconButton(
              key: Key('assign-${code.eventId}'),
              tooltip: 'Assign to an entry',
              onPressed: () => assign(code),
              icon: const Icon(Icons.drive_file_move_outline),
            ),
        ],
      ),
      null,
      null,
      null,
      null,
      null,
      false,
      code == null ? null : 'private/${code.sourceId}/${code.eventId}',
    );
  }

  Widget unifiedCodes(
    List<ManagedEntry> input,
    Map<String, ReceivedCode> codes,
    int now,
    CodesWorkspaceView workspace,
    OrganizationView? org,
    GeneratedTilesView generatedTiles,
    bool showTileTags,
  ) {
    bool known(String id) => org?.preferencesFor(id) != null;
    bool pinned(String id) => org?.preferencesFor(id)?.pinned ?? false;
    Set<String> tags(String id) => org?.preferencesFor(id)?.tagIds ?? const {};
    bool matches(ManagedEntry e) {
      final ownership = filters.intersection({'mine', 'shared'});
      final selectedTags = filters
          .where((v) => v.startsWith('tag/'))
          .map((v) => v.substring(4))
          .toSet();
      return (ownership.isEmpty ||
              ownership.contains(e.manage ? 'mine' : 'shared')) &&
          (selectedTags.isEmpty ||
              tags(e.id).intersection(selectedTags).isNotEmpty);
    }

    final entries = input.where(matches).toList();
    final byId = {for (final e in entries) e.id: e};
    final ordered = sortAccounts(
      entries.map(
        (e) => AccountSortValues(
          id: e.id,
          name: e.service,
          pinned: pinned(e.id),
          score: widget.frequencyScores == null
              ? org?.scoreFor(e.id) ?? 0
              : widget.frequencyScores![e.id] ?? 0,
          createdAt: e.createdAt,
          lastUsedAt:
              _interactionView.localLastUsed[e.id] ?? org?.lastUsedDayFor(e.id),
        ),
      ),
      accountSort,
    ).map((id) => byId[id]!).toList();
    final private = workspace.data.visibleUnassigned(now);
    final fresh =
        entries
            .where(
              (e) =>
                  codes[e.id] != null &&
                  now - codes[e.id]!.receivedAt < freshForMs,
            )
            .toList()
          ..sort(
            (a, b) =>
                codes[b.id]!.receivedAt.compareTo(codes[a.id]!.receivedAt),
          );
    final freshPrivate =
        private
            .where(
              (c) =>
                  now - c.receivedAt < freshForMs &&
                  query.trim().isEmpty &&
                  filters.isEmpty,
            )
            .toList()
          ..sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
    hadFresh = fresh.isNotEmpty || freshPrivate.isNotEmpty;
    Widget section(String title, List<Widget> cards) => cards.isEmpty
        ? const SizedBox.shrink()
        : Padding(
            padding: const EdgeInsets.only(bottom: 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    title,
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      color: context.pal.muted,
                    ),
                  ),
                ),
                LayoutBuilder(
                  builder: (context, box) {
                    final count = box.maxWidth >= 1050
                        ? 3
                        : box.maxWidth >= 680
                        ? 2
                        : 1;
                    final width = (box.maxWidth - (count - 1) * 10) / count;
                    return Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: [
                        for (final card in cards)
                          SizedBox(width: width, child: card),
                      ],
                    );
                  },
                ),
              ],
            ),
          );
    Widget account(ManagedEntry e, {bool arrival = false}) {
      final received = !e.totp || arrival ? codes[e.id] : null;
      final tileView = e.totp && !arrival ? generatedTiles[e.id] : null;
      final generated = tileView?.batch;
      final local = tileView?.local?.active(now) == true
          ? tileView!.local
          : null;
      final value = received?.value ?? local?.value ?? generated?.value;
      final copyId = received != null
          ? 'entry/${e.id}/${received.receivedAt}'
          : local != null
          ? 'local/${e.id}/${local.receivedAt}'
          : generated == null
          ? null
          : 'totp/${e.id}/${generated.periodStartMs}';
      Future<bool> copy() async {
        if (local != null) {
          final displayedLocal = _localTile(e);
          if (displayedLocal == null ||
              !identical(displayedLocal.code, local)) {
            return false;
          }
          final copyOwner = _localOwner;
          final copyGeneration = _localReadGeneration;
          final copyController = widget.controller;
          final copyStore = copyController.store;
          final copied = await _copyWorkspaceLocal(e, displayedLocal);
          if (!copied &&
              mounted &&
              copyOwner != null &&
              _localOwner == copyOwner &&
              copyGeneration == _localReadGeneration &&
              identical(widget.controller, copyController) &&
              identical(copyController.store, copyStore) &&
              displayedLocal.current()) {
            OtpNotices.of(context).show(
              "Couldn't copy this code. Try again.",
              severity: OtpNoticeSeverity.error,
              id: 'local-code-copy',
            );
          }
          return copied;
        }
        if (e.totp && !arrival) {
          return await batch?.copy(e.id, serverOnly: _serverOnlyBatchTiles) ??
              false;
        }
        if (received == null || !widget.controller.canCopyAssigned(received)) {
          return false;
        }
        await widget.onCopyAssigned(received);
        return true;
      }

      final labels = [
        for (final t in org?.tags ?? <PersonalTag>[])
          if (tags(e.id).contains(t.id)) t.label,
      ];
      final tagRow = showTileTags && !arrival
          ? Container(
              height: 34,
              width: double.infinity,
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: context.pal.line)),
              ),
              child: TextButton(
                style: TextButton.styleFrom(
                  alignment: Alignment.centerLeft,
                  minimumSize: Size.zero,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: known(e.id) && !widget.organizationBusy
                    ? () => editAccountTags({e.id})
                    : null,
                child: Row(
                  children: [
                    Icon(
                      labels.isEmpty ? Icons.add : Icons.sell_outlined,
                      size: 16,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        labels.isEmpty ? 'Add tags' : labels.join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            )
          : null;
      // The selection affordance follows the device's primary input, never
      // the viewport width: computers (web or native, touchscreen laptops
      // included) always get checkboxes; touch-primary devices (Android or
      // iOS phone/tablet, app or browser) hold-to-select instead (#432).
      final touchPrimary =
          defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS;
      final selection = !touchPrimary
          ? Checkbox(
              value: selectedAccounts.contains(e.id),
              onChanged: (_) => _interaction.toggle(e.id),
            )
          : null;
      final tile = codeTile(
        e.service,
        e.account,
        value,
        (local != null && tileView?.localCopyAvailable != true) ||
                (local == null && generated != null && !generated.copyable)
            ? null
            : copy,
        true,
        arrival,
        null,
        e.catalogId,
        e.issuer,
        local != null ? local.expiresAt - now : generated?.remainingMs,
        local != null
            ? local.expiresAt - local.receivedAt
            : generated == null
            ? null
            : generated.period * 1000,
        local != null
            ? 'local/${e.id}/${local.receivedAt}'
            : generated == null
            ? null
            : '${e.id}/${generated.periodStartMs}',
        local == null &&
            e.totp &&
            !arrival &&
            (tileView?.awaitingBoundary ?? false),
        copyId,
        local == null && generated != null && !generated.copyable,
        local == null && (generated?.early ?? false),
        tileView?.expectedDigits ?? e.expectedDigits,
        tagRow,
        selection,
        pinned(e.id),
        // Hold-to-select exists only on touch-primary devices (#432).
        touchPrimary ? () => _interaction.toggle(e.id) : null,
        selectedAccounts.isNotEmpty ? () => _interaction.toggle(e.id) : null,
        selectedAccounts.contains(e.id),
        e.totp && !arrival,
      );
      return tile;
    }

    Widget unassigned(UnassignedCode c, {bool arrival = false}) => codeTile(
      'Unassigned code',
      'Only you',
      c.value,
      () async {
        if (!widget.controller.canCopyPrivate(c)) return false;
        await widget.onCopyPrivate(c);
        return true;
      },
      true,
      arrival,
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Details',
            onPressed: () =>
                openDetails(unassignedDetailRoute(c.sourceId, c.eventId)),
            icon: const Icon(Icons.info_outline),
          ),
          if (widget.assignmentEnabled &&
              widget.controller.bridge is AssignmentBridge)
            IconButton(
              key: Key('assign-${c.eventId}'),
              tooltip: 'Assign to an entry',
              onPressed: () => assign(c),
              icon: const Icon(Icons.drive_file_move_outline),
            ),
        ],
      ),
      null,
      null,
      null,
      null,
      null,
      false,
      'private/${c.sourceId}/${c.eventId}',
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        section('New arrivals', [
          for (final e in fresh) account(e, arrival: true),
          for (final c in freshPrivate)
            workspace.contexts.any(
                  (r) =>
                      r.sourceId == c.sourceId &&
                      r.eventId == c.eventId &&
                      r.retained(now),
                )
                ? reviewTile(
                    workspace.contexts.firstWhere(
                      (r) =>
                          r.sourceId == c.sourceId &&
                          r.eventId == c.eventId &&
                          r.retained(now),
                    ),
                    private,
                    now,
                    arrival: true,
                  )
                : unassigned(c, arrival: true),
        ]),
        section('Authenticator accounts', [
          for (final e in ordered.where((e) => e.totp))
            KeyedSubtree(
              key: _batchKeys.putIfAbsent(e.id, () => GlobalKey()),
              child: account(e),
            ),
        ]),
        section('Accounts', [
          for (final e in ordered.where(
            (e) => !e.totp && !fresh.any((f) => f.id == e.id),
          ))
            account(e),
        ]),
        if (filters.isEmpty && query.trim().isEmpty)
          section('Needs assignment', [
            for (final review in workspace.contexts.where(
              (r) =>
                  r.retained(now) &&
                  !freshPrivate.any(
                    (c) => c.sourceId == r.sourceId && c.eventId == r.eventId,
                  ),
            ))
              reviewTile(review, private, now),
            for (final c in private.where(
              (c) =>
                  !freshPrivate.contains(c) &&
                  !workspace.contexts.any(
                    (r) =>
                        r.sourceId == c.sourceId &&
                        r.eventId == c.eventId &&
                        r.retained(now),
                  ),
            ))
              unassigned(c),
          ]),

        if (entries.isEmpty &&
            filters.isNotEmpty &&
            (input.isNotEmpty ||
                private.isNotEmpty ||
                workspace.contexts.isNotEmpty))
          empty(
            'No codes match your filters',
            'Your filters are hiding the codes. Change or clear the filters to see them.',
            action: TextButton(
              onPressed: () => _interaction.filter({}),
              child: const Text('Clear all filters'),
            ),
          )
        else if (entries.isEmpty &&
            private.isEmpty &&
            workspace.contexts.isEmpty)
          empty('No codes yet', 'Add an authenticator or connect a source.'),
      ],
    );
  }

  Future<void> editAccountTags(
    Set<String> ids, {
    OrganizationStore? staged,
    bool fromSelection = false,
  }) async {
    final org = staged ?? widget.organization;
    if (org == null || ids.isEmpty) return;
    final controller = widget.controller;
    final owner = controller.store.ownerId;
    final epoch = widget.tagDialogEpoch;
    final startedEpoch = widget.organizationEpoch;
    final selected = Set<String>.unmodifiable(ids);
    bool sameScope() =>
        mounted &&
        identical(widget.controller, controller) &&
        identical(widget.tagDialogEpoch, epoch) &&
        (widget.readOrganizationEpoch?.call() ?? widget.organizationEpoch) ==
            startedEpoch &&
        controller.store.ownerId == owner;
    bool stableSelection() =>
        (!fromSelection || setEquals(selectedAccounts, selected)) &&
        controller.store.entries.where((e) => selected.contains(e.id)).length ==
            selected.length;
    bool current() =>
        sameScope() &&
        stableSelection() &&
        (staged != null || identical(widget.organization, org));
    if (!current()) return;

    Future<TagSaveResult> commitAndSave(
      bool Function() canRetry,
      void Function(OrganizationStore d) change,
    ) async {
      for (var attempt = 0; ; attempt++) {
        final saved = org.document();
        final d = OrganizationStore()
          ..restore({
            'revision': org.revision,
            ...saved,
            'ranking': <Object>[],
          }, (saved['entries'] as List).map((e) => e['entryId'] as String));
        try {
          change(d);
        } on ArgumentError {
          if (attempt == 0) rethrow;
          return const TagSaveResult(
            TagSaveState.rejected,
            'Tags changed on another device. Check the list and try again.',
          );
        }
        if (!org.applyDraft(saved, d.document())) {
          return const TagSaveResult(
            TagSaveState.rejected,
            'The tags changed while saving.',
          );
        }
        if (staged != null) return const TagSaveResult(TagSaveState.saved);
        final save = widget.saveOrganizationQuietly;
        if (save == null) {
          widget.onOrganizationChanged?.call();
          return const TagSaveResult(TagSaveState.saved);
        }
        final undo = org.rollbackIfUnchanged(saved);
        TagSaveResult result;
        try {
          result = await save(org);
        } catch (_) {
          result = const TagSaveResult(
            TagSaveState.unconfirmed,
            'No confirmation from the server',
          );
        }
        if (result.state == TagSaveState.saved ||
            result.state == TagSaveState.queued) {
          return result;
        }
        if (!sameScope()) return result;
        undo();
        if (result.state != TagSaveState.refreshedConflict ||
            attempt == 1 ||
            !canRetry() ||
            !current()) {
          return result;
        }
      }
    }

    final openingWorkspace = _codesProviders.read(codesWorkspace(controller));
    final selectedEntry = ids.length == 1
        ? openingWorkspace.data.entries
              .where((entry) => entry.id == ids.single)
              .firstOrNull
        : null;
    final tagTitle = selectedEntry == null
        ? 'Manage tags for ${ids.length} ${ids.length == 1 ? 'account' : 'accounts'}'
        : 'Manage tags for ${selectedEntry.service}';
    // Runs one tag action: saves at once, with feedback scoped to this dialog.
    Future<void> run(
      BuildContext dialogContext,
      CodesTagDialog dialog,
      String what,
      void Function(OrganizationStore d) change, {
      bool clearOnSuccess = false,
    }) async {
      if (!dialogContext.mounted ||
          !current() ||
          !controller.signedIn ||
          !dialog.begin()) {
        return;
      }
      TagSaveResult? result;
      var invalid = false;
      try {
        result = await commitAndSave(
          () =>
              dialogContext.mounted &&
              (ModalRoute.of(dialogContext)?.isCurrent ?? false),
          change,
        );
      } on ArgumentError {
        invalid = true;
      }
      if (!dialogContext.mounted || !sameScope()) {
        dialog.retireSaving();
        return;
      }
      dialog.finish(
        result: result,
        valid: !invalid,
        current: current(),
        action: what,
        clearOnSuccess: clearOnSuccess,
      );
    }

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => ProviderScope(
        overrides: [
          codesTagDialog.overrideWith(CodesTagDialog.new),
          _tagDialogEligibility.overrideWith(
            (ref) => watchProjection(
              ref,
              Listenable.merge([epoch, controller]),
              () => current() && controller.signedIn,
            ),
          ),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            final view = ref.watch(codesOrganization(org))!;
            final state = ref.watch(codesTagDialog);
            final dialog = ref.read(codesTagDialog.notifier);
            if (!ref.watch(_tagDialogEligibility)) {
              return AlertDialog(
                title: const Text('Tags'),
                content: const Text(
                  'This selection changed. Close this dialog to view current tags.',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext),
                    child: const Text('Close'),
                  ),
                ],
              );
            }
            final blocked = state.saving || state.unconfirmed;
            bool hasTag(String id, String tagId) =>
                view.preferencesFor(id)?.tagIds.contains(tagId) ?? false;
            bool? stateOf(String tagId) =>
                selected.every((id) => hasTag(id, tagId))
                ? true
                : selected.every((id) => !hasTag(id, tagId))
                ? false
                : null;
            return AlertDialog(
              constraints: const BoxConstraints(maxWidth: 430),
              title: Text(tagTitle),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: ValueKey('new-tag-${state.inputRevision}'),
                            enabled: !blocked,
                            decoration: InputDecoration(
                              labelText: 'New tag',
                              errorText: state.feedback.nameError,
                            ),
                            onChanged: dialog.edit,
                          ),
                        ),
                        IconButton(
                          tooltip: 'Create tag',
                          onPressed: blocked || state.name.trim().isEmpty
                              ? null
                              : () {
                                  final id =
                                      'personal-${DateTime.now().microsecondsSinceEpoch}';
                                  final label = state.name.trim();
                                  run(
                                    context,
                                    dialog,
                                    'create the tag $label',
                                    (d) {
                                      d.createTag(id, label);
                                      for (final t in selected) {
                                        d.setTags(t, {
                                          ...d.preferencesFor(t).tagIds,
                                          id,
                                        });
                                      }
                                    },
                                    clearOnSuccess: true,
                                  );
                                },
                          icon: const Icon(Icons.add),
                        ),
                      ],
                    ),
                    if (state.feedback.failure != null)
                      Padding(
                        key: const Key('tags-failure'),
                        padding: const EdgeInsets.only(top: 8, bottom: 4),
                        child: OtpNotice(
                          message: state.feedback.failure!,
                          detail: state.feedback.detail,
                          dismiss: OtpNoticeDismiss.manual,
                          onDismiss: dialog.dismissFailure,
                        ),
                      ),
                    if (state.feedback.queued != null)
                      OtpNotice(
                        message: state.feedback.queued!,
                        severity: OtpNoticeSeverity.info,
                      ),
                    for (final tag in view.tags)
                      CheckboxListTile(
                        tristate: true,
                        title: Row(
                          children: [
                            Expanded(child: Text(tag.label)),
                            IconButton(
                              tooltip: 'Rename ${tag.label}',
                              icon: const Icon(Icons.edit_outlined, size: 18),
                              onPressed: blocked
                                  ? null
                                  : () async {
                                      var name = tag.label;
                                      final next = await showDialog<String>(
                                        context: context,
                                        builder: (c) => AlertDialog(
                                          constraints: const BoxConstraints(
                                            maxWidth: 400,
                                          ),
                                          title: const Text('Rename tag'),
                                          content: TextFormField(
                                            initialValue: name,
                                            onChanged: (v) => name = v,
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () => Navigator.pop(c),
                                              child: const Text('Cancel'),
                                            ),
                                            FilledButton(
                                              onPressed: () =>
                                                  Navigator.pop(c, name),
                                              child: const Text('Save'),
                                            ),
                                          ],
                                        ),
                                      );
                                      if (next != null && context.mounted) {
                                        run(
                                          context,
                                          dialog,
                                          'rename the tag ${tag.label}',
                                          (d) => d.renameTag(tag.id, next),
                                        );
                                      }
                                    },
                            ),
                            IconButton(
                              tooltip: 'Delete ${tag.label}',
                              icon: const Icon(Icons.delete_outline, size: 18),
                              onPressed: blocked
                                  ? null
                                  : () async {
                                      final yes = await showDialog<bool>(
                                        context: context,
                                        builder: (c) => AlertDialog(
                                          constraints: const BoxConstraints(
                                            maxWidth: 400,
                                          ),
                                          title: Text('Delete ${tag.label}?'),
                                          content: const Text(
                                            'This removes the tag from all accounts.',
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(c, false),
                                              child: const Text('Cancel'),
                                            ),
                                            FilledButton(
                                              onPressed: () =>
                                                  Navigator.pop(c, true),
                                              child: const Text('Delete'),
                                            ),
                                          ],
                                        ),
                                      );
                                      if (yes == true && context.mounted) {
                                        run(
                                          context,
                                          dialog,
                                          'delete the tag ${tag.label}',
                                          (d) => d.deleteTag(tag.id),
                                        );
                                      }
                                    },
                            ),
                          ],
                        ),
                        value: stateOf(tag.id),
                        onChanged: blocked
                            ? null
                            : (_) {
                                final on = stateOf(tag.id) != true;
                                run(context, dialog, 'update the tags', (d) {
                                  for (final t in selected) {
                                    final tags = {
                                      ...d.preferencesFor(t).tagIds,
                                    };
                                    on ? tags.add(tag.id) : tags.remove(tag.id);
                                    d.setTags(t, tags);
                                  }
                                });
                              },
                      ),
                    if (ids.length > 1 &&
                        view.tags.any((tag) => stateOf(tag.id) == null))
                      Container(
                        key: const Key('mixed-tags-info'),
                        margin: const EdgeInsets.only(top: 12),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: context.pal.accent.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: context.pal.accent.withValues(alpha: 0.25),
                          ),
                        ),
                        child: const Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(Icons.info_outline, size: 20),
                            SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                'Mixed tags stay unchanged unless you tick or untick them for all selected accounts.',
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              actions: [
                FilledButton(
                  onPressed: state.saving
                      ? null
                      : () => Navigator.pop(dialogContext),
                  child: const Text('Done'),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget empty(String title, String body, {Widget? action}) => Card(
    child: Padding(
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Text(body),
          if (action != null) ...[const SizedBox(height: 10), action],
        ],
      ),
    ),
  );

  Widget body(
    CodesWorkspaceView workspace,
    OrganizationView? org,
    GeneratedTilesView generatedTiles,
    int now,
    bool showTileTags,
  ) {
    if (workspace.mutationUpdating) {
      final feedback = const Padding(
        padding: EdgeInsets.all(24),
        child: Card(
          child: Padding(
            padding: EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.sync, size: 28),
                SizedBox(height: 16),
                Text('Updating shared accounts...'),
                SizedBox(height: 8),
                Text(
                  'The next refresh may wait up to 15 seconds before starting. Loading depends on your connection.',
                ),
              ],
            ),
          ),
        ),
      );
      if (workspace.data.entries.isEmpty) return feedback;
      return _bodyContent(workspace, org, generatedTiles, now, showTileTags);
    }
    return _bodyContent(workspace, org, generatedTiles, now, showTileTags);
  }

  Widget _bodyContent(
    CodesWorkspaceView workspace,
    OrganizationView? org,
    GeneratedTilesView generatedTiles,
    int now,
    bool showTileTags,
  ) {
    if (workspace.phase == CodesWorkspacePhase.loading) {
      return const Padding(
        padding: EdgeInsets.all(40),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (workspace.phase == CodesWorkspacePhase.signedOut) {
      return const SizedBox.shrink();
    }
    if (workspace.phase == CodesWorkspacePhase.cleared) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Updating your codes automatically',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              const Text(
                'Codes were cleared from this view. Your account data has not been deleted.',
              ),
              const SizedBox(height: 14),
            ],
          ),
        ),
      );
    }

    if (workspace.phase != CodesWorkspacePhase.loaded) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                workspace.phase == CodesWorkspacePhase.rateLimited
                    ? 'Too many requests'
                    : 'Could not load your codes',
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                workspace.phase == CodesWorkspacePhase.rateLimited
                    ? 'Updates will retry automatically in a moment.'
                    : 'Waiting for your connection. Updates will retry automatically.',
              ),
              const SizedBox(height: 14),
            ],
          ),
        ),
      );
    }
    final store = workspace.data;
    final q = query.trim().toLowerCase();
    bool match(ManagedEntry e) =>
        '${e.service} ${e.account}'.toLowerCase().contains(q);
    final entries = store.entries.where(match).toList();
    final codes = {for (final c in store.visibleCodes(now)) c.entryId: c};
    return unifiedCodes(
      entries,
      codes,
      now,
      workspace,
      org,
      generatedTiles,
      showTileTags,
    );
  }

  /// Pick one owned entry, then hand the irreversible confirmation (with its
  /// passkey step) to [AssignmentDialog]. Nothing is assigned before that.
  Future<void> assign(UnassignedCode code) async {
    final raw = widget.controller.bridge;
    if (!widget.assignmentEnabled || raw is! AssignmentBridge) return;
    final AssignmentBridge bridge = raw as AssignmentBridge;
    final store = widget.controller.store;
    final owner = store.ownerId;
    if (!code.active(widget.clock())) return;
    if (['unknown', 'pending', 'submitting'].contains(bridge.assignmentState)) {
      // A previous attempt is unresolved: reconcile it, send nothing new.
      final done = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => AssignmentDialog(
          bridge: bridge,
          sourceId: '',
          eventId: '',
          entryId: '',
        ),
      );
      if (done == true && mounted) {
        closeDetails();
      }
      return;
    }
    final owned = _dialogEntries(widget.controller)
        .where((e) => e.manage)
        .toList();
    final target = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        constraints: const BoxConstraints(maxWidth: 400),
        key: const Key('assign-picker'),
        title: const Text('Choose an entry'),
        children: [
          for (final e in owned)
            SimpleDialogOption(
              key: Key('assign-to-${e.id}'),
              onPressed: () => Navigator.pop(context, e.id),
              child: Text(
                e.account.isEmpty ? e.service : '${e.service} · ${e.account}',
              ),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                key: const Key('assign-picker-cancel'),
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
            ),
          ),
        ],
      ),
    );
    if (!mounted ||
        target == null ||
        widget.controller.store.ownerId != owner ||
        !code.active(widget.clock()) ||
        !widget.controller.store
            .visibleUnassigned(widget.clock())
            .contains(code) ||
        !store.entries.any((e) => e.id == target && e.manage)) {
      return;
    }
    final done = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AssignmentDialog(
        bridge: bridge,
        sourceId: code.sourceId,
        eventId: code.eventId,
        entryId: target,
      ),
    );
    if (done == true && mounted && widget.controller.store.ownerId == owner) {
      closeDetails();
    }
  }

  bool editable(ManagedEntry e) =>
      widget.entryEditEnabled &&
      e.manage &&
      widget.controller.bridge is EntryManagementBridge;

  void editEntry(ManagedEntry e) => openDetails(accountDetailRoute(e.id));

  Widget? routedDetails(
    CodesWorkspaceView workspace,
    OrganizationView? organizationView,
    CodesDetailView navigation,
    int now,
  ) {
    final detail = parseDetailRoute(navigation.route);
    if (detail == null || workspace.phase != CodesWorkspacePhase.loaded) {
      return null;
    }
    final owner = workspace.data.ownerId;
    final controller = widget.controller;
    bool current() =>
        mounted &&
        identical(widget.controller, controller) &&
        identical(navigation.workspace, controller) &&
        controller.signedIn &&
        controller.hasLoaded &&
        controller.store.ownerId == owner &&
        navigation.owner == owner &&
        _details.isCurrent(navigation.ticket);
    void unavailable() {
      if (controller.loading) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            !identical(widget.controller, controller) ||
            controller.loading ||
            !_details.claimUnavailable(navigation.ticket)) {
          return;
        }
        closeDetails(refresh: false);
      });
    }

    if (!current()) {
      unavailable();
      return const SizedBox.shrink();
    }
    if (detail.accountId != null) {
      final matches = workspace.data.entries.where(
        (e) => e.id == detail.accountId,
      );
      if (matches.isEmpty) {
        unavailable();
        return const SizedBox.shrink();
      }
      final e = matches.first;
      final org = widget.organization;
      final ids =
          organizationView?.preferencesFor(e.id)?.tagIds ?? const <String>{};
      return AccountDetailsPage(
        key: ValueKey('details/$owner/${e.id}'),
        entry: e,
        bridge: editable(e)
            ? widget.controller.bridge as EntryManagementBridge
            : null,
        isCurrent: current,
        organization: org,
        editTags: org == null || widget.organizationBusy
            ? null
            : (draft) => editAccountTags({e.id}, staged: draft),
        onOrganizationSaved: widget.saveOrganization,
        onClose: closeDetails,
        tags: [
          for (final t in organizationView?.tags ?? const <PersonalTag>[])
            if (ids.contains(t.id)) t.label,
        ],
        onTags: org == null || widget.organizationBusy
            ? null
            : () => editAccountTags({e.id}),
        onConfirmed: ({service, account}) {
          if (current()) {
            widget.controller.applyEntryEdit(
              e.id,
              service: service,
              account: account,
            );
          }
        },
      );
    }
    if (detail.sharing) {
      final builder = widget.sharePanelBuilder;
      final ids = workspace.data.entries
          .where((e) => selectedAccounts.contains(e.id) && e.manage)
          .map((e) => e.id)
          .toSet();
      if (builder == null || ids.isEmpty) {
        unavailable();
        return const SizedBox.shrink();
      }
      return builder(Set.unmodifiable(ids), closeDetails);
    }
    final reviews = workspace.contexts.where(
      (r) =>
          r.sourceId == detail.sourceId &&
          r.eventId == detail.eventId &&
          r.retained(now),
    );
    final codes = workspace.data
        .visibleUnassigned(now)
        .where(
          (c) => c.sourceId == detail.sourceId && c.eventId == detail.eventId,
        );
    if (reviews.isEmpty && codes.isEmpty) {
      unavailable();
      return const SizedBox.shrink();
    }
    final review = reviews.isEmpty ? null : reviews.first;
    final code = codes.isEmpty ? null : codes.first;
    final sources = workspace.data.sources.where(
      (s) => s.id == detail.sourceId,
    );
    return Scaffold(
      key: const Key('unassigned-details'),
      appBar: AppBar(
        leading: IconButton(
          tooltip: 'Back to codes',
          onPressed: closeDetails,
          icon: const Icon(Icons.arrow_back),
        ),
        title: const Text('Unassigned details'),
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              ListTile(
                title: const Text('Source'),
                subtitle: Text(
                  review?.sourceLabel ??
                      (sources.isEmpty ? 'Not available' : sources.first.label),
                ),
              ),
              if (review != null) ...[
                ListTile(
                  title: const Text('From'),
                  subtitle: Text(review.sender),
                ),
                ListTile(
                  title: Text(review.contentLabel),
                  subtitle: Text(
                    review.redactedText ?? 'Message details unavailable.',
                  ),
                ),
                if (review.truncated) const Text('Text shortened.'),
              ],
              ListTile(
                title: const Text('Received'),
                subtitle: Text(
                  DateTime.fromMillisecondsSinceEpoch(
                    review?.receivedAt ?? code!.receivedAt,
                  ).toLocal().toString(),
                ),
              ),
              if (code != null &&
                  widget.assignmentEnabled &&
                  widget.controller.bridge is AssignmentBridge)
                FilledButton.icon(
                  key: Key('assign-${code.eventId}'),
                  onPressed: () {
                    if (current()) assign(code);
                  },
                  icon: const Icon(Icons.drive_file_move_outline),
                  label: const Text('Assign to an account'),
                ),
              if (review != null && widget.controller.bridge is RuleBridge)
                RulesCapable(
                  bridge: widget.controller.bridge as RuleBridge,
                  builder: (context, cap) => cap?.available == true
                      ? OutlinedButton.icon(
                          key: const Key('save-review-rule'),
                          onPressed: () => ruleFromReview(review),
                          icon: const Icon(Icons.rule),
                          label: const Text('Save future matching rule'),
                        )
                      : const SizedBox.shrink(),
                ),
              if (code == null)
                const Text(
                  'This code has expired. Its redacted details are still available.',
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> addAuthenticator() async {
    final controller = widget.controller;
    final interaction = _interaction;
    final scope = interaction.capture();
    bool active() =>
        mounted && identical(widget.controller, controller) && scope();
    final id = await addTotpDialog(
      context,
      controller.bridge as TotpManagementBridge,
      importSaver: widget.importSaver,
      importSaverNow: () => active() ? widget.importSaver : null,
      identityAlive: active,
      existingImports: controller.importDuplicateKeys,
    );
    if (id == null || !active() || !mounted) return;
    if (id.isNotEmpty) {
      await showDialog<void>(
        context: context,
        builder: (_) => TotpEntryDialog(
          bridge: controller.bridge,
          entryId: id,
          identityAlive: active,
          observeRetirement: (callback) =>
              active() ? interaction.onRetired(callback) : () {},
        ),
      );
    }
    if (active()) {
      controller.resume();
      await controller.refresh();
    }
  }

  Future<void> removeSelection() async {
    final controller = widget.controller;
    final bridge = controller.bridge;
    if (bridge is! EntryDeleteBridge || bridge is! EntryRemovalBridge) return;
    final owner = controller.store.ownerId;
    final scope = _interaction.capture();
    final selection = selectedAccounts;
    bool current() =>
        mounted &&
        scope() &&
        identical(widget.controller, controller) &&
        controller.signedIn &&
        controller.store.ownerId == owner;
    bool stillSame(ManagedEntry saved) => controller.store.entries.any(
      (entry) =>
          entry.id == saved.id &&
          entry.manage == saved.manage &&
          entry.service == saved.service &&
          entry.account == saved.account,
    );
    final rows = _dialogEntries(controller)
        .where((e) => selection.contains(e.id))
        .toList();
    if (!current() || rows.isEmpty || !_interaction.beginRemoval()) return;
    final owned = rows.where((e) => e.manage).length;
    final shared = rows.length - owned;
    var completed = 0;
    var sent = false;
    try {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Delete selected accounts?'),
          content: SingleChildScrollView(
            child: Text(
              [
                ...rows.map(
                  (e) =>
                      '${e.service}${e.account.isEmpty ? '' : ' (${e.account})'}: ${e.manage ? 'delete owned account' : 'remove shared access'}',
                ),
                if (owned > 0)
                  'Delete $owned owned ${owned == 1 ? 'account' : 'accounts'}, including ${owned == 1 ? 'its TOTP key' : 'their TOTP keys'}, saved codes and email/SMS rules. There is no Undo for this online deletion. Source connections will stay connected.',
                if (shared > 0)
                  'Remove $shared shared ${shared == 1 ? 'account' : 'accounts'} only from your account. ${shared == 1 ? 'Its owner' : 'Their owners'} and other recipients keep ${shared == 1 ? 'it' : 'them'}. Opening a new invite can add ${shared == 1 ? 'it' : 'them'} again.',
              ].join('\n\n'),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: const Key('selection-delete-confirm'),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Delete'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted || !current()) return;
      if (!setEquals(selection, selectedAccounts) || !rows.every(stillSame)) {
        OtpNotices.of(context).show(
          'The selected accounts changed. Review the selection before trying again.',
          severity: OtpNoticeSeverity.error,
        );
        return;
      }
      for (final row in rows) {
        if (!mounted || !current()) return;
        if (!stillSame(row)) {
          OtpNotices.of(context).show(
            '$completed confirmed. The remaining selection changed. Review it before trying again.',
            severity: OtpNoticeSeverity.error,
          );
          return;
        }
        sent = true;
        if (row.manage) {
          await (bridge as EntryDeleteBridge).deleteEntry(row.id);
        } else {
          await (bridge as EntryRemovalBridge).removeSharedEntry(row.id);
        }
        completed++;
        if (current()) {
          controller.applyEntryRemoval(row.id);
          _interaction.remove(row.id);
        }
      }
    } catch (_) {
      if (mounted && current()) {
        OtpNotices.of(context).show(
          '$completed confirmed. The next change was not confirmed. Refresh before trying again.',
          severity: OtpNoticeSeverity.error,
        );
      }
    } finally {
      if (mounted && identical(widget.controller, controller) && scope()) {
        if (sent && current()) controller.refreshAfterMutation();
        _interaction.finishRemoval();
      }
    }
  }

  Widget searchField(bool compact, bool offlineView) => Semantics(
    label: 'Search services or accounts',
    child: TextField(
      key: const ValueKey('search-codes'),
      controller: searchController,
      textInputAction: TextInputAction.search,
      decoration: InputDecoration(
        hintText: 'Search accounts',
        prefixIcon: const Icon(Icons.search, size: 20),
        suffixIcon: query.isEmpty
            ? (offlineView
                  ? Tooltip(
                      message:
                          'Offline. Showing the copy saved on this device.',
                      child: Icon(
                        Icons.cloud_off_outlined,
                        key: const Key('offline-indicator'),
                        size: 18,
                        color: context.pal.muted,
                      ),
                    )
                  : null)
            : IconButton(
                key: const Key('search-clear'),
                tooltip: 'Clear search',
                icon: const Icon(Icons.close, size: 18),
                onPressed: clearSearch,
              ),
        filled: true,
        fillColor: context.pal.field,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(vertical: 11),
        border: const OutlineInputBorder(
          borderRadius: BorderRadius.all(Radius.circular(24)),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: const BorderRadius.all(Radius.circular(24)),
          borderSide: BorderSide(color: context.pal.accent, width: 1.5),
        ),
      ),
      onChanged: _interaction.search,
    ),
  );

  /// Selection actions. Mobile replaces the top bar with icon buttons;
  /// desktop floats a labeled toolbar at the bottom centre and leaves the
  /// header, search and filters in place.
  Widget selectionToolbar(
    CodeStoreView projection,
    OrganizationView? organizationView, {
    bool floating = false,
    double maxWidth = 600,
  }) {
    final org = widget.organization;
    bool known(String id) => organizationView?.preferencesFor(id) != null;
    final allPinned = selectedAccounts.every(
      (id) => organizationView?.preferencesFor(id)?.pinned ?? false,
    );
    final input = projection.entries;
    void pin() {
      final store = org;
      final controller = widget.controller;
      final owner = controller.store.ownerId;
      final epoch = widget.organizationEpoch;
      bool current() =>
          mounted &&
          identical(widget.controller, controller) &&
          identical(widget.organization, store) &&
          (widget.readOrganizationEpoch?.call() ?? widget.organizationEpoch) ==
              epoch &&
          controller.store.ownerId == owner;
      if (store == null || widget.organizationBusy || !current()) return;
      final before = store.document();
      final live = store.view();
      final ids = Set<String>.unmodifiable(
        selectedAccounts.where((id) => live.preferencesFor(id) != null),
      );
      if (ids.isEmpty) return;
      final intent = (
        entryIds: ids,
        pinned: !selectedAccounts.every(
          (id) => live.preferencesFor(id)?.pinned ?? false,
        ),
      );
      store.setPinnedFor(intent.entryIds, intent.pinned);
      final save = widget.saveOrganization;
      final savePin = widget.savePinOrganization;
      if (save == null && savePin == null) {
        widget.onOrganizationChanged?.call();
        return;
      }
      final undo = store.rollbackIfUnchanged(before);
      unawaited(() async {
        final saved =
            await (savePin == null ? save!(store) : savePin(store, intent))
                .catchError((Object _) => false);
        if (!saved && current()) undo();
      }());
    }

    void tags() => editAccountTags(
      selectedAccounts.where(known).toSet(),
      fromSelection: true,
    );
    final canEdit = org != null && !widget.organizationBusy;
    final canRemove =
        !_interactionView.removalBusy &&
        widget.controller.bridge is EntryDeleteBridge &&
        widget.controller.bridge is EntryRemovalBridge;
    final shareIds = input
        .where((e) => selectedAccounts.contains(e.id) && e.manage)
        .map((e) => e.id)
        .toSet();
    final canShare =
        (widget.onShareEntries != null || widget.sharePanelBuilder != null) &&
        shareIds.isNotEmpty &&
        shareIds.length == selectedAccounts.length;
    void share() {
      if (widget.sharePanelBuilder != null) {
        openDetails(sharingDetailRoute);
      } else {
        widget.onShareEntries?.call(Set.unmodifiable(shareIds));
      }
    }

    final canDetails =
        selectedAccounts.length == 1 &&
        input.any((e) => selectedAccounts.contains(e.id));
    void details() =>
        editEntry(input.firstWhere((e) => selectedAccounts.contains(e.id)));
    final pinIcon = allPinned
        ? const _UnpinIcon()
        : const Icon(Icons.push_pin_outlined);
    final pinLabel = allPinned ? 'Unpin' : 'Pin';
    final count = Semantics(
      label: '${selectedAccounts.length} selected',
      child: ExcludeSemantics(
        child: Text(
          floating
              ? '${selectedAccounts.length} selected'
              : '${selectedAccounts.length}',
          style: floating ? const TextStyle(fontWeight: FontWeight.w600) : null,
        ),
      ),
    );
    if (floating) {
      Widget action(
        String label,
        Widget icon,
        VoidCallback? onPressed, {
        Key? key,
      }) => Tooltip(
        message: label,
        child: TextButton.icon(
          key: key,
          onPressed: onPressed,
          icon: icon,
          label: Text(label),
        ),
      );
      return Material(
        key: const Key('selection-toolbar'),
        type: MaterialType.transparency,
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: context.pal.card,
            shape: StadiumBorder(side: BorderSide(color: context.pal.line)),
            shadows: const [
              BoxShadow(
                color: Color(0x33000000),
                blurRadius: 16,
                offset: Offset(0, 4),
              ),
            ],
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxWidth - 16),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Clear selection',
                      onPressed: () => _interaction.clearSelection(),
                      icon: const Icon(Icons.close),
                    ),
                    count,
                    const SizedBox(width: 12),
                    action(pinLabel, pinIcon, canEdit ? pin : null),
                    action(
                      'Tags',
                      const Icon(Icons.sell_outlined),
                      canEdit ? tags : null,
                    ),
                    action(
                      'Share',
                      const Icon(Icons.people_outline),
                      canShare ? share : null,
                      key: const Key('selection-share'),
                    ),
                    action(
                      'Delete',
                      const Icon(Icons.delete_outline),
                      canRemove ? removeSelection : null,
                      key: const Key('selection-delete'),
                    ),
                    action(
                      'Details',
                      const Icon(Icons.info_outline),
                      canDetails ? details : null,
                      key: selectedAccounts.length == 1
                          ? Key('edit-${selectedAccounts.single}')
                          : null,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    Widget mobileAction(
      String label,
      Widget icon,
      VoidCallback? callback, {
      Key? key,
    }) => SizedBox(
      height: 48,
      width: 44,
      child: IconButton(
        key: key,
        tooltip: label,
        iconSize: 24,
        constraints: const BoxConstraints(minHeight: 48),
        padding: EdgeInsets.zero,
        onPressed: callback,
        icon: icon,
      ),
    );
    return SizedBox(
      width: double.infinity,
      height: 48,
      child: Row(
        key: const Key('selection-toolbar'),
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          mobileAction(
            'Clear selection',
            const Icon(Icons.close),
            () => _interaction.clearSelection(),
          ),
          count,
          const Spacer(),
          mobileAction(pinLabel, pinIcon, canEdit ? pin : null),
          mobileAction(
            'Tags',
            const Icon(Icons.sell_outlined),
            canEdit ? tags : null,
          ),
          mobileAction(
            'Share',
            const Icon(Icons.people_outline),
            canShare ? share : null,
            key: const Key('selection-share'),
          ),
          if (widget.controller.bridge is EntryRemovalBridge)
            mobileAction(
              'Delete',
              const Icon(Icons.delete_outline),
              canRemove ? removeSelection : null,
              key: const Key('selection-delete'),
            ),
          mobileAction(
            'Details',
            const Icon(Icons.info_outline),
            canDetails ? details : null,
            key: selectedAccounts.length == 1
                ? Key('edit-${selectedAccounts.single}')
                : null,
          ),
        ],
      ),
    );
  }

  Widget tagRecoveryNotice() => Padding(
    padding: const EdgeInsets.all(12),
    child: OtpNotice(
      key: const Key('tag-check-needed'),
      message: 'An earlier tag change is unconfirmed. Check the current tags before trying again.',
      dismiss: OtpNoticeDismiss.persistent,
      actionLabel: 'Check tags',
      onAction: widget.onCheckTagChanges,
    ),
  );

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _codesProviders,
    child: Consumer(
      builder: (context, ref, child) {
        ref.watch(codesInteraction);
        final workspace = ref.watch(codesWorkspace(widget.controller));
        final preference = widget.tileDisplayPreference;
        final panelHost = AdaptivePanelScope.maybeOf(context);
        panelHost?.onPanelOpened = closeDetailsForPanel;
        final dockedPanel = ref.watch(adaptivePanelPresentation(panelHost));
        return _buildCodes(
          workspace,
          workspace.phase == CodesWorkspacePhase.signedOut
              ? null
              : ref.watch(codesOrganization(widget.organization)),
          ref.watch(
            codesGeneratedTiles((
              controller: widget.controller,
              source: _generatedTiles,
              screenBinding: _generatedBinding,
            )),
          ),
          ref.watch(codesDetails),
          ref.watch(codesDisplayTime(widget.clock)).sample,
          preference == null
              ? widget.showTileTags
              : ref.watch(tileTagsPresentation(preference)),
          dockedPanel?.widget,
          dockedPanel?.dismissible == true ? panelHost?.close : null,
        );
      },
    ),
  );

  Widget _buildCodes(
    CodesWorkspaceView workspace,
    OrganizationView? organization,
    GeneratedTilesView generatedTiles,
    CodesDetailView navigation,
    int Function() sampleTime,
    bool showTileTags,
    Widget? panel,
    VoidCallback? onPanelDismiss,
  ) => LayoutBuilder(
    builder: (context, size) {
      final now = sampleTime();
      final detailPage = routedDetails(
        workspace,
        organization,
        navigation,
        now,
      );
      final slot = panel ?? detailPage;
      if (slot != null &&
          adaptivePanelModeFor(size.maxWidth) == AdaptivePanelMode.fullScreen) {
        return widget.tagCheckNeeded && panel == null
            ? Column(
                children: [
                  tagRecoveryNotice(),
                  Expanded(child: slot),
                ],
              )
            : slot;
      }
      final desktop = size.maxWidth > 700;
      _showCopyButton = desktop;
      queueBatchSelection();
      final list = ListView(
        controller: _batchScroll,
        physics: const AlwaysScrollableScrollPhysics(),
        // Same side gutter at every width and column count.
        padding: EdgeInsets.fromLTRB(12, desktop ? 20 : 14, 12, 30),
        children: [
          if (!desktop &&
              _interactionView.copy.showTutorial &&
              workspace.phase == CodesWorkspacePhase.loaded &&
              hasCopyableCard(workspace.data, generatedTiles, now))
            copyTutorial(),
          if (widget.tagCheckNeeded) tagRecoveryNotice(),
          widget.organizationNotice ??
              CodesOrganizationNotice(
                message: widget.organizationMessage,
                isError: widget.organizationMessageIsError,
                onDismiss: widget.onOrganizationMessageDismissed,
              ),
          body(workspace, organization, generatedTiles, now, showTileTags),
          const SizedBox(height: 20),
          if (workspace.connectionLost) ...[
            const OtpNotice(
              key: Key('connection-lost'),
              message: 'Connection to the server was lost. Reload the page.',
              dismiss: OtpNoticeDismiss.manual,
            ),
            if (widget.pageReload != null)
              TextButton.icon(
                key: const Key('connection-reload'),
                onPressed: () => widget.pageReload!.call(),
                icon: const Icon(Icons.refresh),
                label: const Text('Reload'),
              ),
          ],
          if (_canAddTotp) const SizedBox(height: 80),
          // Room under the last card for the floating desktop toolbar.
          if (desktop && selectedAccounts.isNotEmpty)
            const SizedBox(height: 72),
        ],
      );
      final tags = [...?organization?.tags];
      int tagCount(String id) => workspace.data.entries
          .where(
            (e) =>
                organization?.preferencesFor(e.id)?.tagIds.contains(id) ??
                false,
          )
          .length;
      tags.sort((a, b) {
        final n = tagCount(b.id).compareTo(tagCount(a.id));
        return n != 0
            ? n
            : a.label.toLowerCase().compareTo(b.label.toLowerCase());
      });
      final filterChoices = [
        const CodeFilterChoice('mine', 'Mine'),
        const CodeFilterChoice('shared', 'Shared'),
        for (final t in tags) CodeFilterChoice('tag/${t.id}', t.label),
      ];
      final listContent = RevealedFilterList(
        mobile: !desktop,
        filters: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(
            children: [
              Expanded(
                child: CodeFilterRow(
                  choices: filterChoices,
                  selection: _codesProviders,
                ),
              ),
              AccountSortButton(
                value: accountSort,
                onChanged: _interaction.sort,
              ),
            ],
          ),
        ),
        child: list,
      );
      // Keep the scrollable mounted while a readiness check adds or removes
      // the warning. Only the space above the list should change.
      final content = Column(
        children: [
          widget.statusCard ?? const SizedBox.shrink(),
          Expanded(child: listContent),
        ],
      );
      final accountButton = IconButton(
        tooltip: 'Account & security',
        onPressed: widget.onOpenAccount,
        icon: widget.profileEmail == null
            ? SizedBox(
                key: ValueKey('home-profile-loading'),
                width: 32,
                height: 32,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: context.pal.line,
                    shape: BoxShape.circle,
                  ),
                ),
              )
            : ProfileAvatar(
                key: ValueKey(widget.profileEmail),
                email: widget.profileEmail!,
                googlePicture: widget.profilePicture,
                size: 32,
              ),
      );
      final workspacePage = Scaffold(
        floatingActionButton:
            _canAddTotp && !(desktop && selectedAccounts.isNotEmpty)
            ? FloatingActionButton.extended(
                tooltip: 'Add authenticator',
                backgroundColor: context.pal.brand,
                foregroundColor: context.pal.onBrand,
                icon: const Icon(Icons.add),
                label: const Text('Add authenticator'),
                onPressed: addAuthenticator,
              )
            : null,
        body: SafeArea(
          child: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): () {
                if (selectedAccounts.isNotEmpty) {
                  _interaction.clearSelection();
                }
              },
            },
            child: Focus(
              autofocus: true,
              skipTraversal: true,
              child: Stack(
                children: [
                  Column(
                    children: [
                      if (widget.pendingSignIns != null) widget.pendingSignIns!,
                      Container(
                        key: const Key('product-top-bar'),
                        height: desktop ? 76 : 64,
                        padding: desktop
                            ? EdgeInsets.zero
                            : const EdgeInsets.symmetric(horizontal: 16),
                        decoration: BoxDecoration(
                          color: context.pal.card,
                          border: Border(
                            bottom: BorderSide(color: context.pal.line),
                          ),
                        ),
                        // Desktop mirrors the content grid below: the brand sits over
                        // the 232-wide nav column, the search fills the content
                        // column, and the account button ends at the content column's
                        // right edge.
                        child: selectedAccounts.isNotEmpty && !desktop
                            ? selectionToolbar(workspace.data, organization)
                            : desktop
                            ? Center(
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(
                                    maxWidth: 1100,
                                  ),
                                  child: Row(
                                    children: [
                                      if (widget.showHeaderBrand)
                                        SizedBox(
                                          width: 180,
                                          child: Padding(
                                            padding: const EdgeInsets.only(
                                              left: 24,
                                            ),
                                            child: FittedBox(
                                              fit: BoxFit.scaleDown,
                                              alignment: Alignment.centerLeft,
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Image.memory(
                                                    ottyImage,
                                                    key: const Key(
                                                      'web-header-brand',
                                                    ),
                                                    width: 42,
                                                    height: 42,
                                                  ),
                                                  const SizedBox(width: 8),
                                                  Text(
                                                    'OTPanda',
                                                    style: TextStyle(
                                                      fontWeight:
                                                          FontWeight.w800,
                                                      fontFamily:
                                                          'BricolageGrotesque',
                                                      fontSize: 23,
                                                      letterSpacing: -1,
                                                      color: context.pal.ink,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      if (!widget.showHeaderBrand)
                                        const SizedBox(width: 24),
                                      Expanded(
                                        child:
                                            workspace.phase ==
                                                    CodesWorkspacePhase
                                                        .loaded &&
                                                searchable
                                            ? searchField(
                                                false,
                                                workspace.offlineView,
                                              )
                                            : const SizedBox.shrink(),
                                      ),
                                      const SizedBox(width: 8),
                                      accountButton,
                                      const SizedBox(width: 24),
                                    ],
                                  ),
                                ),
                              )
                            : Row(
                                children: [
                                  if (widget.showHeaderBrand) ...[
                                    Image.memory(
                                      ottyImage,
                                      key: const Key('web-header-brand'),
                                      width: 42,
                                      height: 42,
                                    ),
                                    const SizedBox(width: 10),
                                  ],
                                  Expanded(
                                    child:
                                        workspace.phase ==
                                                CodesWorkspacePhase.loaded &&
                                            searchable
                                        ? searchField(
                                            true,
                                            workspace.offlineView,
                                          )
                                        : const SizedBox.shrink(),
                                  ),
                                  const SizedBox(width: 6),
                                  accountButton,
                                ],
                              ),
                      ),
                      Expanded(
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 1100),
                            child: content,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (desktop && selectedAccounts.isNotEmpty)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 16,
                      child: Center(
                        child: selectionToolbar(
                          workspace.data,
                          organization,
                          floating: true,
                          maxWidth: size.maxWidth - 32,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
      if (slot == null) return workspacePage;
      return AdaptiveSidePanelLayout(
        width: size.maxWidth,
        main: workspacePage,
        panel: slot,
        rowKey: const Key('details-right-panel'),
        dividerColor: context.pal.line,
        onBarrierDismiss: panel == null ? closeDetails : onPanelDismiss,
      );
    },
  );
}

/// A slashed pin indicates the action (unpin), not merely the current state.
class _UnpinIcon extends StatelessWidget {
  const _UnpinIcon();
  @override
  Widget build(BuildContext context) => SizedBox(
    key: const Key('unpin-icon'),
    width: 24,
    height: 24,
    child: Stack(
      children: [
        const Icon(Icons.push_pin_outlined),
        Positioned.fill(
          child: CustomPaint(
            painter: _UnpinSlash(
              IconTheme.of(context).color ?? context.pal.ink,
              context.pal.card,
            ),
          ),
        ),
      ],
    ),
  );
}

class _UnpinSlash extends CustomPainter {
  const _UnpinSlash(this.color, this.background);
  final Color color, background;
  @override
  void paint(Canvas canvas, Size size) {
    final a = Offset(size.width * .15, size.height * .15);
    final b = Offset(size.width * .85, size.height * .85);
    canvas.drawLine(
      a,
      b,
      Paint()
        ..color = background
        ..strokeWidth = 5,
    );
    canvas.drawLine(
      a,
      b,
      Paint()
        ..color = color
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(covariant _UnpinSlash old) =>
      old.color != color || old.background != background;
}
