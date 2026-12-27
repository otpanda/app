import 'dart:async';

import 'package:flutter/foundation.dart';

import '../codes_frequency.dart';
import '../local_codes_display.dart';
import '../offline_totp/native_offline_workspace_runtime.dart';
import '../offline_totp/native_seed_custody.dart';
import '../offline_totp/native_workspace_code_reader.dart';
import '../offline_totp/native_workspace_snapshot.dart';
import '../offline_totp/native_workspace_unlock.dart';
import '../offline_totp/secret_store.dart';
import '../read_workspace_controller.dart';
import 'native_workspace_admission.dart';
import 'native_logout_recovery.dart';

/// Binds authenticated snapshots and independent cold local admission. Every
/// await is fenced by the local-unlock generation; no session is manufactured.
class NativeWorkspaceCoordinator extends ChangeNotifier {
  NativeWorkspaceCoordinator({
    required this.admission,
    required this.custody,
    required this.keys,
    required this.runtime,
    required this.locallyUnlocked,
    this.locallyMayPresent,
    this.foregroundGeneration,
  }) {
    runtime.addListener(_runtimeProjectionChanged);
  }
  final NativeWorkspaceAdmission admission;
  final NativeSeedCustody custody;
  final SecretStore keys;
  final NativeOfflineWorkspaceRuntime runtime;
  final bool Function() locallyUnlocked;
  final bool Function()? locallyMayPresent;
  final int Function()? foregroundGeneration;
  NativeWorkspaceScope? scope;
  bool unavailable = false;
  bool _disposed = false, _opening = false;
  int _generation = 0;
  int _localDisplayGeneration = 0;
  int _issuedAuthorityCheck = 0, _settledAuthorityCheck = 0;
  Object? _hydrationFlight;
  ReadWorkspaceController? _controller;
  final _offlineViewSource = ValueNotifier<(ReadWorkspaceController?, bool)>((
    null,
    false,
  ));

  /// The online view can change even when no snapshot is safe to persist.
  /// Keep this presentation signal separate from admission notifications.
  Listenable get offlineViewChanges => _offlineViewSource;
  void _notifyOfflineView() {
    if (!_disposed) _offlineViewSource.value = (_controller, offlineView);
  }

  int _savedRevision = -1;
  CodesFrequencyScope? _frequencyScope;
  ({CodesFrequencyScope scope, Map<String, double> scores})? _savedFrequency;

  CodesFrequencyScope _rankScope(NativeWorkspaceScope s) =>
      (owner: s.owner, install: s.install, epoch: s.epoch);

  void _setFrequencyScope(NativeWorkspaceScope? s) {
    final next = s == null ? null : _rankScope(s);
    if (_frequencyScope == next) return;
    _frequencyScope = next;
    _savedFrequency = null;
    _controller?.setCodesFrequencyScope(next);
  }

  String? _admittedOwner;
  Future<void> _operations = Future.value();
  ({int generation, Future<void> done})? _discovery;
  int _discoveryRevision = 0;
  Future<void> _serial(Future<void> Function() action) {
    final next = _operations.catchError((_) {}).then((_) => action());
    _operations = next;
    return next;
  }

  ({NativeWorkspaceScope scope, String sessionId, bool automatic})?
  _retiredQueueProof;

  /// Check at the point of each externally visible queue operation, not only
  /// on the callback reporting retirement. Native blocks an owed or newly
  /// retired epoch even when its method response was lost or retry did it.
  Future<bool> verifyMountedAuthority(
    NativeWorkspaceScope expected, {
    required bool permitRetiredUpload,
  }) async {
    final generation = _generation;
    final foreground = foregroundGeneration?.call();
    final retired = uploadOnly;
    bool current() =>
        active(generation) &&
        foregroundGeneration?.call() == foreground &&
        identical(scope, expected) &&
        uploadOnly == retired;
    if (!current() || (retired && !permitRetiredUpload)) return false;
    final check = ++_issuedAuthorityCheck;
    NativeWorkspaceScope? native;
    try {
      if (!retired) {
        native = await admission.discover();
      } else {
        final prior = _retiredQueueProof;
        if (prior == null || !prior.scope.same(expected)) return false;
        native = prior.automatic
            ? (await admission.automaticRecovery(
                expected.owner,
                prior.sessionId,
              ))?.scope
            : (await admission.retiredForUpload(
                expected.owner,
                prior.sessionId,
              ))?.scope;
      }
    } catch (_) {
      /* An unreadable proof grants nothing. */
    }
    if (!current() || check < _settledAuthorityCheck) return false;
    _settledAuthorityCheck = check;
    final allowed = native != null && expected.same(native);
    if (!retired) {
      if (!allowed) _localDisplayGeneration++;
      runtime.suspendNativeAdmission(expected.owner, expected.epoch, !allowed);
    }
    return allowed;
  }

  bool get uploadOnly => runtime.uploadOnly;
  bool get hasLocalView {
    final s = scope, saved = runtime.snapshot;
    return s != null &&
        saved != null &&
        runtime.canPresentOrEdit &&
        saved.ownerId == s.owner &&
        saved.installId == s.install &&
        saved.epoch == s.epoch;
  }

  bool get hasPresentationView {
    final s = scope;
    return !_disposed &&
        (locallyMayPresent ?? locallyUnlocked)() &&
        s != null &&
        runtime.holdsPresentationScope(s.owner, s.install, s.epoch);
  }

  void _runtimeProjectionChanged() {
    if (_disposed) return;
    final rankScope = _frequencyScope;
    if (rankScope != null &&
        runtime.isLocalEpochRetired(rankScope.owner, rankScope.epoch)) {
      _setFrequencyScope(null);
    }
    if (hasLocalView) {
      _hydrate();
    } else if (!hasPresentationView) {
      _controller?.withdrawLocalHydration();
      _controller?.withdrawCachedCodesFrequency();
    }
  }

  /// Only an already mounted, locally hydrated Codes screen is eligible to
  /// prepare a cold renewal frame before publishing the server session.
  bool get showsColdHydration {
    final c = _controller;
    return c != null &&
        c.locallyHydrated &&
        c.hasLoaded &&
        c.signedIn &&
        !c.suspended &&
        c.store.ownerId == scope?.owner;
  }

  /// True while the regular screen shows the saved copy.
  bool get offlineView => _controller?.offlineView ?? false;
  bool active(int generation) =>
      !_disposed && generation == _generation && locallyUnlocked();

  // An observed discovery failure revokes display proofs without changing
  // workspace admission, reopening, the ordinary batch path, or online state.
  void _observeLocalDisplayAdmission(
    NativeWorkspaceScope? expected,
    NativeWorkspaceScope? found,
    int generation,
  ) {
    if (expected != null &&
        active(generation) &&
        identical(scope, expected) &&
        (found == null || !expected.same(found))) {
      _localDisplayGeneration++;
      if (!uploadOnly) {
        _settledAuthorityCheck = ++_issuedAuthorityCheck;
        runtime.suspendNativeAdmission(expected.owner, expected.epoch, true);
      }
      notifyListeners();
    }
  }

  Future<LocalDisplayResult?> readLocalDisplay(
    String owner, {
    Map<String, int>? periodStarts,
  }) => _readLocalDisplay(owner, periodStarts: periodStarts);

  Future<LocalDisplayResult?> readColdRenewalDisplay(
    NativeWorkspaceScope expected, {
    required ColdRenewalCodeSource source,
    required bool Function() pending,
  }) => _readLocalDisplay(
    expected.owner,
    cold: (expected: expected, source: source, pending: pending),
  );

  Future<LocalDisplayResult?> _readLocalDisplay(
    String owner, {
    Map<String, int>? periodStarts,
    ({
      NativeWorkspaceScope expected,
      ColdRenewalCodeSource source,
      bool Function() pending,
    })?
    cold,
  }) async {
    if (uploadOnly) return null;
    final s = scope, saved = runtime.snapshot, generation = _generation;
    final c = _controller;
    if (c == null ||
        s == null ||
        saved == null ||
        (cold != null && !identical(cold.expected, s)) ||
        s.owner != owner ||
        saved.ownerId != owner ||
        saved.installId != s.install ||
        saved.epoch != s.epoch) {
      return null;
    }
    final storeAtRead = c.store, displayGeneration = _localDisplayGeneration;
    final foreground = foregroundGeneration?.call();
    bool sameScope() =>
        generation == _generation &&
        !_disposed &&
        _localDisplayGeneration == displayGeneration &&
        identical(scope, s) &&
        identical(_controller, c) &&
        c.signedIn &&
        !c.suspended &&
        c.store.ownerId == owner;
    // The read must still be able to prove a recovered admission. The
    // stricter presentation fence only governs an already returned value.
    bool current() => active(generation) && sameScope();
    bool mayPresent() => hasPresentationView && sameScope();
    // Keep the store fence on an in-flight read. An equivalent authenticated
    // snapshot may replace the store object without removing the authority
    // or entry eligibility of an already verified displayed period.
    bool readCurrent() =>
        current() &&
        identical(c.store, storeAtRead) &&
        foregroundGeneration?.call() == foreground &&
        (cold?.pending() ?? true);
    Future<bool> stillAdmitted() async {
      if (!readCurrent()) return false;
      if (cold == null) {
        return await verifyMountedAuthority(s, permitRetiredUpload: false) &&
            readCurrent();
      }
      // The root brackets this read with exact, settled native binding proofs.
      // Each catalog/generation call also checks that proof on the worker.
      // Ordinary discovery could recover files or alter mounted admission.
      return true;
    }

    if (!await stillAdmitted()) return null;
    final answer = cold == null
        ? await runtime.readLocalDisplay(
            owner,
            periodStarts: periodStarts,
            isCurrent: readCurrent,
          )
        : await runtime.readColdRenewalDisplay(
            owner,
            source: cold.source,
            isCurrent: readCurrent,
          );
    if (answer == null || !await stillAdmitted() || !answer.current()) {
      return null;
    }
    return (
      codes: answer.codes,
      invalidated: answer.invalidated,
      current: () => current() && answer.current(),
      present: () => mayPresent() && answer.present(),
    );
  }

  Future<void> discover() {
    final generation = _generation, revision = ++_discoveryRevision;
    final foreground = foregroundGeneration?.call();
    bool current() =>
        active(generation) &&
        revision == _discoveryRevision &&
        foregroundGeneration?.call() == foreground;
    final done = _serial(() => _discover(generation, foreground)).whenComplete(
      () {
        if (!current()) return;
        _discovery = null;
        // Even exact same-scope discovery does not otherwise notify. A warning
        // hidden while discovery was pending needs a new catalog check now.
        notifyListeners();
      },
    );
    _discovery = (generation: generation, done: done);
    scheduleMicrotask(() {
      if (current() && _discovery != null) notifyListeners();
    });
    return done;
  }

  /// Give already-queued discovery a brief chance to reopen before the
  /// regular batch path falls back. Never start admission or change backoff.
  Future<T?> localCodesAfterReopen<T>(Future<T?> Function() read) async {
    final generation = _generation;
    if (!active(generation)) return null;
    final discovery = _discovery;
    if (!hasLocalView &&
        discovery != null &&
        discovery.generation == generation) {
      try {
        await discovery.done.timeout(const Duration(seconds: 2));
      } catch (_) {
        // The existing local read and normal fallback decide what is usable.
      }
    }
    if (!active(generation)) return null;
    return read();
  }

  /// Read the same securely admitted workspace as the entry cache. If startup
  /// discovery is already in flight, the first server paint can await it.
  Future<CachedCodesFrequency?> initialCodesFrequency(String owner) =>
      localCodesAfterReopen(() async {
        final currentScope = scope;
        if (currentScope == null ||
            currentScope.owner != owner ||
            !hasLocalView) {
          return null;
        }
        if (!await verifyMountedAuthority(
              currentScope,
              permitRetiredUpload: false,
            ) ||
            !identical(scope, currentScope) ||
            !hasLocalView) {
          return null;
        }
        return _readMountedFrequency(currentScope);
      });

  CachedCodesFrequency? _readMountedFrequency(NativeWorkspaceScope s) {
    final generation = _generation, displayGeneration = _localDisplayGeneration;
    final rankScope = _rankScope(s);
    bool current() =>
        active(generation) &&
        _localDisplayGeneration == displayGeneration &&
        identical(scope, s) &&
        _frequencyScope == rankScope &&
        hasLocalView;
    if (!current()) return null;
    final scores = runtime.readCodesFrequency(s.owner);
    return scores == null
        ? null
        : (scope: rankScope, scores: scores, current: current);
  }

  Future<void> _discover(int generation, int? foreground) async {
    bool current() =>
        active(generation) && foregroundGeneration?.call() == foreground;
    if (_opening || !current()) return;
    _opening = true;
    final expected = scope, check = ++_issuedAuthorityCheck;
    try {
      NativeWorkspaceScope? found;
      try {
        found = await admission.discover();
      } catch (_) {
        if (current()) {
          _observeLocalDisplayAdmission(expected, null, generation);
        }
        rethrow;
      }
      if (!current()) return;
      _observeLocalDisplayAdmission(expected, found, generation);
      if (!current() || found == null || check < _settledAuthorityCheck) {
        return;
      }
      // The root and lock listener can both request discovery on resume.
      // Recheck native admission, but do not close a ready workspace to
      // reopen the exact same scope during the same unlocked generation.
      if (scope?.same(found) == true &&
          runtime.phase == NativeOfflineWorkspacePhase.ready) {
        if (!uploadOnly && identical(expected, scope)) {
          _settledAuthorityCheck = check;
          runtime.suspendNativeAdmission(found.owner, found.epoch, false);
          // A parked mount did not re-run the open-time custody recovery.
          // Resume pending work only after exact native scope is proved anew.
          if (runtime.pendingAddIds.isNotEmpty ||
              runtime.custodyCleanupPending) {
            await runtime.restorePendingCustody(
              isCurrent: () =>
                  current() && identical(expected, scope) && hasLocalView,
            );
          }
        }
        return;
      }
      await _open(found, false, generation);
    } catch (_) {
      if (current()) {
        unavailable = true;
        notifyListeners();
      }
    } finally {
      _opening = false;
    }
  }

  Future<void> _open(
    NativeWorkspaceScope found,
    bool create,
    int generation, {
    bool uploadOnly = false,
    bool discardRetired = false,
    bool Function()? authenticated,
  }) async {
    final foreground = foregroundGeneration?.call();
    bool current() =>
        active(generation) &&
        foregroundGeneration?.call() == foreground &&
        (authenticated?.call() ?? true);
    if (!current()) return;
    var opening = true;
    bool localLease() =>
        active(generation) &&
        (opening
            ? current()
            : (!uploadOnly || (authenticated?.call() ?? true)));
    await runtime.open(
      keys: keys,
      custody: custody,
      namespace: found.namespace,
      path: found.path,
      owner: found.owner,
      install: found.install,
      epoch: found.epoch,
      admittedFreshWorkspace: create,
      uploadOnly: uploadOnly,
      discardRetired: discardRetired,
      stillLocallyUnlocked: localLease,
    );
    if (!current()) {
      if (active(generation)) runtime.lock();
      return;
    }
    if (runtime.phase != NativeOfflineWorkspacePhase.ready) {
      throw StateError('Workspace unavailable');
    }
    // Authentication authorizes opening this successor, not its lifetime.
    // A normal scope now uses the local admission/unlock fence like a cold
    // open. The retired upload-only scope continues to require live auth.
    opening = false;
    scope = found;
    _setFrequencyScope(
      uploadOnly || runtime.isLocalEpochRetired(found.owner, found.epoch)
          ? null
          : found,
    );
    if (!uploadOnly) _retiredQueueProof = null;
    _admittedOwner = found.owner;
    unavailable = false;
    _hydrate();
    notifyListeners();
  }

  // The Settings switch still requires a positive readiness result for On.
  Future<bool> offlineReady(String owner) async {
    final s = scope, generation = _generation;
    final displayGeneration = _localDisplayGeneration;
    if (s == null || s.owner != owner || !active(generation)) return false;
    final ready = await runtime.hasUsableSeeds(owner);
    return ready &&
        active(generation) &&
        identical(scope, s) &&
        _localDisplayGeneration == displayGeneration;
  }

  /// Positive-only proof for the "Works offline" tag: every managed
  /// authenticator entry in this exact mounted scope has actually been
  /// generated by the local reader. Null keeps uncertainty separate, so an
  /// unreadable or superseded workspace is never reported as not ready.
  /// Never generates a code and never consults the server's session flags.
  Future<bool?> offlineGeneratedReadiness(String owner) async {
    final s = scope;
    if (s == null || s.owner != owner) return null;
    final generation = _generation, displayGeneration = _localDisplayGeneration;
    bool current() =>
        active(generation) &&
        identical(scope, s) &&
        _localDisplayGeneration == displayGeneration &&
        hasLocalView;
    if (!current()) return null;
    final proven = runtime.hasGeneratedOfflineCodes(owner);
    return current() ? proven : null;
  }

  /// Catalog eligibility for the exact current scope, with uncertainty kept
  /// separate for the Codes banner. Never generates codes.
  Future<bool?> offlineReadiness(String owner) async {
    final s = scope;
    if (s == null || s.owner != owner) return null;
    final generation = _generation, discoveryRevision = _discoveryRevision;
    final displayGeneration = _localDisplayGeneration;
    bool current() =>
        active(generation) &&
        identical(scope, s) &&
        _discovery == null &&
        _discoveryRevision == discoveryRevision &&
        _localDisplayGeneration == displayGeneration &&
        hasLocalView;
    if (!current()) return null;
    final ready = await runtime.catalogOfflineReadiness(owner);
    if (!current() || ready == null) return null;
    if (ready) return true;
    // A complete catalog can be negative for an old warm mount. Require a
    // fresh, exact native proof before using that result as a warning. This
    // read only gates the warning; it does not change the workspace authority.
    try {
      final admitted = await admission.discover();
      return current() && admitted != null && s.same(admitted) ? false : null;
    } catch (_) {
      return null;
    }
  }

  /// Caller has verified this owner from a fresh authenticated session response.
  /// This never enables custody or enrolls a device implicitly.
  Future<void> admitAuthenticated(
    String owner, {
    bool Function()? authenticated,
  }) {
    final generation = _generation;
    return _serial(() => _admitAuthenticated(owner, generation, authenticated));
  }

  Future<void> _admitAuthenticated(
    String owner,
    int generation,
    bool Function()? authenticated,
  ) async {
    bool current() => active(generation) && (authenticated?.call() ?? true);
    if (!current()) return;
    try {
      final state = await custody.readOwnerState(owner);
      if (!current() || !state.enabled) return;
      _admittedOwner = owner;
      final admitted = await admission.admit(owner, state.epoch);
      if (!current()) return;
      if (scope == null ||
          !scope!.same(admitted.scope) ||
          runtime.phase != NativeOfflineWorkspacePhase.ready) {
        await _open(
          admitted.scope,
          admitted.create,
          generation,
          authenticated: authenticated,
        );
      }
      if (!current() || runtime.phase != NativeOfflineWorkspacePhase.ready) {
        return;
      }
      await admission.confirm(admitted.scope);
      if (!current()) return;
      // The confirmed identifier may be reboxed by native, but the mounted
      // authority is unchanged. Preserve the exact current scope token.
      if (scope?.same(admitted.scope) != true) scope = admitted.scope;
      _published();
    } catch (_) {
      if (current()) {
        unavailable = true;
        notifyListeners();
      }
    }
  }

  Future<({NativeWorkspaceScope scope, bool discard})?> openRetiredForUpload(
    String owner,
    String sessionId,
    bool Function() authenticated,
  ) async {
    final generation = _generation;
    ({NativeWorkspaceScope scope, bool discard})? settled;
    await _serial(() async {
      bool current() => active(generation) && authenticated();
      if (!current()) return;
      final old = await admission.retiredForUpload(owner, sessionId);
      if (!current() || old == null) return;
      _retiredQueueProof = (
        scope: old.scope,
        sessionId: sessionId,
        automatic: false,
      );
      if (scope?.same(old.scope) != true ||
          !uploadOnly ||
          runtime.phase != NativeOfflineWorkspacePhase.ready ||
          runtime.snapshot == null) {
        await _open(
          old.scope,
          false,
          generation,
          uploadOnly: true,
          discardRetired: old.discard,
          authenticated: authenticated,
        );
      }
      if (current() && uploadOnly && scope?.same(old.scope) == true) {
        _retiredQueueProof = (
          scope: scope!,
          sessionId: sessionId,
          automatic: false,
        );
        settled = old;
      }
    });
    return active(generation) && authenticated() ? settled : null;
  }

  Future<bool> openAutomaticRetiredForUpload(
    String owner,
    String sessionId,
    bool Function() authenticated,
  ) async {
    final generation = _generation;
    var opened = false;
    await _serial(() async {
      bool current() => active(generation) && authenticated();
      if (!current()) return;
      final proof = await admission.automaticRecovery(owner, sessionId);
      if (!current() || proof == null) return;
      _retiredQueueProof = (
        scope: proof.scope,
        sessionId: sessionId,
        automatic: true,
      );
      if (scope?.same(proof.scope) != true ||
          !uploadOnly ||
          runtime.phase != NativeOfflineWorkspacePhase.ready ||
          runtime.snapshot == null) {
        await _open(
          proof.scope,
          false,
          generation,
          uploadOnly: true,
          authenticated: authenticated,
        );
      }
      opened = current() && uploadOnly && scope?.same(proof.scope) == true;
      if (opened) {
        _retiredQueueProof = (
          scope: scope!,
          sessionId: sessionId,
          automatic: true,
        );
      }
    });
    return opened && active(generation) && authenticated();
  }

  Future<bool> rolloverAuthenticated(
    String owner,
    String sessionId,
    bool Function() authenticated,
  ) =>
      _rolloverAuthenticated(owner, sessionId, authenticated, automatic: false);

  Future<bool> automaticRolloverAuthenticated(
    String owner,
    String sessionId,
    bool Function() authenticated,
  ) => _rolloverAuthenticated(owner, sessionId, authenticated, automatic: true);

  Future<bool> _rolloverAuthenticated(
    String owner,
    String sessionId,
    bool Function() authenticated, {
    required bool automatic,
  }) async {
    final generation = _generation;
    var published = false;
    await _serial(() async {
      bool current() => active(generation) && authenticated();
      if (!current()) return;
      final state = await custody.readOwnerState(owner);
      if (!current() || !state.enabled || scope?.epoch == state.epoch) return;
      final auto = automatic
          ? await admission.prepareAutomaticRecovery(
              owner,
              state.epoch,
              sessionId,
            )
          : null;
      final manual = automatic
          ? null
          : await admission.prepareRollover(owner, state.epoch, sessionId);
      final previous = auto?.scope ?? manual?.scope;
      if (!current() || previous == null) return;
      // Close old database and remove its dispatch authority before changing
      // its epoch. A response for the retired mount cannot update the new one.
      scope = null;
      _setFrequencyScope(null);
      _localDisplayGeneration++;
      runtime.lock();
      await NativeWorkspaceUnlockSession.advanceRetiredEpoch(
        keys: keys,
        namespace: previous.namespace,
        path: previous.path,
        owner: owner,
        install: previous.install,
        previous: previous.epoch,
        next: state.epoch,
        discard: manual?.discard ?? false,
        automaticReason: auto?.reason.wire,
        current: current,
      );
      if (!current()) return;
      final next = auto != null
          ? await admission.finishAutomaticRecovery(
              auto,
              state.epoch,
              sessionId,
            )
          : await admission.finishRollover(previous, state.epoch, sessionId);
      if (!current()) return;
      // Do not stage any previously published Codes view as new data. Wait
      // for the first genuinely refreshed authenticated result for this scope.
      final controller = _controller;
      _savedRevision = controller?.publishedRevision ?? -1;
      await _open(next, false, generation, authenticated: authenticated);
      if (!current() || scope?.same(next) != true) return;
      published = true;
      if (controller != null && !controller.suspended) {
        unawaited(controller.refresh());
      } else if (!automatic && controller != null) {
        await _readSuspendedManualSuccessor(controller, next, current);
      }
    });
    return published;
  }

  Future<void> _readSuspendedManualSuccessor(
    ReadWorkspaceController controller,
    NativeWorkspaceScope successor,
    bool Function() currentAdmission,
  ) async {
    final viewCurrent = controller.captureSuspendedSnapshotLease();
    bool current() =>
        currentAdmission() &&
        identical(scope, successor) &&
        identical(_controller, controller) &&
        viewCurrent() &&
        !uploadOnly &&
        runtime.snapshot == null;
    if (!current()) return;
    try {
      await admission.requireBoundSession(successor);
      if (!current()) return;
      final fresh = await controller.readSuspendedSuccessorSnapshot(
        owner: successor.owner,
        install: successor.install,
        epoch: successor.epoch,
        stillCurrent: current,
      );
      if (fresh == null || !current()) return;
      await admission.requireBoundSession(successor);
      if (!current()) return;
      runtime.publishAuthenticated(fresh);
      unavailable = false;
      notifyListeners();
    } catch (_) {
      // No positive fresh proof: leave the new cache empty, never use the
      // retired projection or infer readiness from the enrollment response.
    }
  }

  void bind(ReadWorkspaceController controller) {
    if (_controller == controller) return;
    _controller?.removeListener(_published);
    _controller?.withdrawLocalHydration();
    _hydrationFlight = null;
    _controller = controller;
    _savedRevision = -1;
    _savedFrequency = null;
    controller.setCodesFrequencyScope(_frequencyScope);
    controller.addListener(_published);
    _published();
  }

  void unbind(ReadWorkspaceController controller) {
    if (_controller != controller) return;
    controller.removeListener(_published);
    _controller = null;
    _hydrationFlight = null;
    _notifyOfflineView();
  }

  /// Shows the copy saved on this device on the regular screen until the
  /// server's own list arrives. Never replaces a list that already loaded.
  void _hydrate() {
    final c = _controller, s = scope, saved = runtime.snapshot;
    if (c == null || s == null || saved == null || _hydrationFlight != null) {
      return;
    }
    final generation = _generation;
    bool current() =>
        active(generation) &&
        identical(_controller, c) &&
        identical(scope, s) &&
        identical(runtime.snapshot, saved) &&
        hasLocalView &&
        !c.hasLoaded &&
        !c.locallyHydrated &&
        c.signedIn;
    if (!current()) return;
    final flight = _hydrationFlight = Object();
    unawaited(() async {
      try {
        if (!await verifyMountedAuthority(s, permitRetiredUpload: false) ||
            !current()) {
          return;
        }
        c.hydrateUnlocked(
          saved,
          owner: s.owner,
          install: s.install,
          epoch: s.epoch,
          cachedCodesFrequency: _readMountedFrequency(s),
        );
      } catch (_) {
        // No usable proof or no longer the same controller.
      } finally {
        if (identical(_hydrationFlight, flight)) _hydrationFlight = null;
      }
    }());
  }

  void _published() {
    _notifyOfflineView();
    if (!hasLocalView) {
      if (!hasPresentationView) _controller?.withdrawLocalHydration();
      if (uploadOnly) return;
    }
    _hydrate();
    final c = _controller, s = scope, generation = _generation;
    if (c == null ||
        s == null ||
        !active(generation) ||
        (runtime.snapshot != null && !hasLocalView) ||
        c.loading ||
        !c.signedIn ||
        !c.hasLoaded ||
        c.locallyHydrated ||
        c.message.isNotEmpty ||
        c.store.ownerId != s.owner) {
      return;
    }
    bool changed = false;
    if (c.publishedRevision != _savedRevision) {
      final saved = NativeWorkspaceSnapshot(
        ownerId: s.owner,
        installId: s.install,
        epoch: s.epoch,
        savedAtMs: c.clock(),
        entries: c.store.entries,
        codes: c.store.visibleCodes(c.clock()),
        sources: c.store.sources,
        unassigned: c.store.visibleUnassigned(c.clock()),
      );
      try {
        runtime.publishAuthenticated(saved);
        _savedRevision = c.publishedRevision;
        unavailable = false;
      } catch (_) {
        unavailable = true;
      }
      changed = true;
    }
    final rankScope = _rankScope(s);
    final frequency = c.persistableCodesFrequency;
    if (frequency != null &&
        c.codesFrequencyScope == rankScope &&
        _frequencyScope == rankScope &&
        (_savedFrequency?.scope != rankScope ||
            !identical(frequency, _savedFrequency?.scores)) &&
        runtime.saveCodesFrequency(s.owner, frequency)) {
      _savedFrequency = (scope: rankScope, scores: frequency);
    }
    if (changed) notifyListeners();
  }

  void localLockChanged() {
    if (!locallyUnlocked()) {
      lock();
    } else {
      unawaited(discover());
    }
  }

  /// Let already-started workspace operations drain before native exact
  /// ordinary retirement. New admission must be gated by the caller until
  /// this returns. The native worker still owns comparison and readback.
  Future<bool> settleOrdinarySignOut(
    NativeWorkspaceScope? expected, {
    required bool Function() currentSession,
    required Future<bool> Function() settleExact,
  }) async {
    var moved = false;
    await _serial(() async {
      bool current() =>
          !_disposed && identical(scope, expected) && currentSession();
      if (!current()) return;
      moved = await settleExact();
      if (moved && current()) _admittedOwner = null;
    });
    return moved;
  }

  /// Captures only the currently mounted in-memory instance. The native
  /// journal owns the durable identity, including its incarnation. Capture
  /// never changes scope, cancels a write or calls native invalidate.
  ({NativeWorkspaceScope target, int generation})? captureLogoutWriter(
    LogoutWorkspace expected,
  ) {
    final mounted = scope;
    if (_disposed ||
        mounted == null ||
        mounted.owner != expected.owner ||
        mounted.install != expected.install ||
        mounted.epoch != expected.epoch) {
      return null;
    }
    return (target: mounted, generation: _generation);
  }

  /// After protected receipt confirmation and exact native denial, serialize
  /// behind established discovery/admission operations. Close only the
  /// captured writer and fence future in-memory completions. Deliberately
  /// never call invalidate: the old native binding is cleanup evidence.
  Future<bool> closeConfirmedLogoutWriter(
    ({NativeWorkspaceScope target, int generation}) writer, {
    required Future<bool> Function() verifyProtectedDenial,
    required Future<bool> Function() drainExactWriters,
    bool Function()? originalSessionCurrent,
    Duration runtimeDrainTimeout = const Duration(seconds: 8),
  }) async {
    var closed = false;
    await _serial(() async {
      bool sameWriter() =>
          !_disposed &&
          writer.generation == _generation &&
          identical(scope, writer.target) &&
          originalSessionCurrent?.call() != false;
      if (!sameWriter() || !await verifyProtectedDenial() || !sameWriter()) {
        return;
      }
      final exactScope = writer.target;
      final drained = await Future.wait([
        runtime.drainConfirmedLogoutCustody(
          owner: exactScope.owner,
          install: exactScope.install,
          epoch: exactScope.epoch,
          timeout: runtimeDrainTimeout,
        ),
        drainExactWriters(),
      ]);
      if (drained.any((done) => !done) || !sameWriter()) return;
      lock();
      _setFrequencyScope(null);
      _retiredQueueProof = null;
      closed = true;
    });
    return closed;
  }

  void lock() {
    ++_generation;
    _discovery = null;
    scope = null;
    _savedRevision = -1;
    _savedFrequency = null;
    runtime.lock();
    if (!_disposed) notifyListeners();
  }

  Future<void> invalidate() {
    lock();
    _setFrequencyScope(null);
    // Queue after every in-flight admit, including one whose native reply has
    // not arrived. Read its owner at execution, never lose that durable grant.
    return _serial(() async {
      final owner = _admittedOwner;
      if (owner == null) return;
      await admission.invalidate(owner);
      _admittedOwner = null;
    });
  }

  @override
  void dispose() {
    _disposed = true;
    runtime.removeListener(_runtimeProjectionChanged);
    _controller?.removeListener(_published);
    _offlineViewSource.dispose();
    lock();
    super.dispose();
  }
}
