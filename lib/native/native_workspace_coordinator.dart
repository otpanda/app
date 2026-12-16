import 'dart:async';

import 'package:flutter/foundation.dart';

import '../local_codes_display.dart';
import '../local_readiness_diagnostic.dart';
import '../offline_totp/native_offline_workspace_runtime.dart';
import '../offline_totp/native_seed_custody.dart';
import '../offline_totp/native_workspace_snapshot.dart';
import '../offline_totp/secret_store.dart';
import '../read_workspace_controller.dart';
import 'native_workspace_admission.dart';

/// Binds authenticated snapshots and independent cold local admission. Every
/// await is fenced by the local-unlock generation; no session is manufactured.
class NativeWorkspaceCoordinator extends ChangeNotifier {
  NativeWorkspaceCoordinator({
    required this.admission,
    required this.custody,
    required this.keys,
    required this.runtime,
    required this.locallyUnlocked,
    this.readinessDiagnostic,
  });
  final NativeWorkspaceAdmission admission;
  final NativeSeedCustody custody;
  final SecretStore keys;
  final NativeOfflineWorkspaceRuntime runtime;
  final bool Function() locallyUnlocked;
  final LocalReadinessDiagnostic? readinessDiagnostic;
  NativeWorkspaceScope? scope;
  bool unavailable = false;
  bool _disposed = false, _opening = false;
  int _generation = 0;
  int _localDisplayGeneration = 0;
  ReadWorkspaceController? _controller;
  int _savedRevision = -1;
  String? _admittedOwner;
  Future<void> _operations = Future.value();
  ({int generation, Future<void> done})? _discovery;
  Future<void> _serial(Future<void> Function() action) {
    final next = _operations.catchError((_) {}).then((_) => action());
    _operations = next;
    return next;
  }

  bool get hasLocalView => scope != null && runtime.snapshot != null;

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
      notifyListeners();
    }
  }

  Future<LocalDisplayResult?> readLocalDisplay(String owner) async {
    final s = scope, saved = runtime.snapshot, generation = _generation;
    final c = _controller;
    final check =
        c != null &&
            active(generation) &&
            c.signedIn &&
            !c.suspended &&
            c.store.ownerId == owner
        ? readinessDiagnostic?.begin()
        : null;
    if (c == null ||
        s == null ||
        saved == null ||
        s.owner != owner ||
        saved.ownerId != owner ||
        saved.installId != s.install ||
        saved.epoch != s.epoch) {
      check?.update(
        admission: s != null && s.owner != owner ? false : null,
        workspace: false,
      );
      return null;
    }
    final store = c.store, displayGeneration = _localDisplayGeneration;
    bool current() =>
        active(generation) &&
        _localDisplayGeneration == displayGeneration &&
        identical(c.store, store) &&
        identical(scope, s) &&
        identical(_controller, c) &&
        c.signedIn &&
        !c.suspended &&
        c.store.ownerId == owner;
    if (!current()) return null;
    bool diagnosisCurrent() => current() && identical(runtime.snapshot, saved);
    check?.update(workspace: true);
    Future<bool> stillAdmitted() async {
      try {
        final found = await admission.discover();
        if (current()) {
          if (diagnosisCurrent()) {
            check?.update(admission: found != null && s.same(found));
          }
          _observeLocalDisplayAdmission(s, found, generation);
        }
        return current() && found != null && s.same(found);
      } catch (_) {
        if (current()) _observeLocalDisplayAdmission(s, null, generation);
        return false;
      }
    }

    if (!await stillAdmitted()) return null;
    final answer = await runtime.readLocalDisplay(
      owner,
      observeSeedEligibility: check == null
          ? null
          : (value) {
              if (diagnosisCurrent()) check.update(seed: value);
            },
    );
    if (answer == null || !await stillAdmitted() || !answer.current()) {
      if (diagnosisCurrent()) check?.update(display: false);
      return null;
    }
    if (diagnosisCurrent()) check?.update(display: answer.codes.isNotEmpty);
    return (
      codes: answer.codes,
      routing: answer.routing,
      current: () => current() && answer.current(),
    );
  }

  Future<void> discover() {
    final generation = _generation;
    final done = _serial(() => _discover(generation));
    _discovery = (generation: generation, done: done);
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

  Future<void> _discover(int generation) async {
    if (_opening || !active(generation)) return;
    _opening = true;
    final expected = scope;
    try {
      NativeWorkspaceScope? found;
      try {
        found = await admission.discover();
      } catch (_) {
        _observeLocalDisplayAdmission(expected, null, generation);
        rethrow;
      }
      _observeLocalDisplayAdmission(expected, found, generation);
      if (!active(generation) || found == null) return;
      // The root and lock listener can both request discovery on resume.
      // Recheck native admission, but do not close a ready workspace to
      // reopen the exact same scope during the same unlocked generation.
      if (scope?.same(found) == true &&
          runtime.phase == NativeOfflineWorkspacePhase.ready) {
        return;
      }
      await _open(found, false, generation);
    } catch (_) {
      if (active(generation)) {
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
    int generation,
  ) async {
    if (!active(generation)) return;
    await runtime.open(
      keys: keys,
      custody: custody,
      namespace: found.namespace,
      path: found.path,
      owner: found.owner,
      install: found.install,
      epoch: found.epoch,
      admittedFreshWorkspace: create,
      stillLocallyUnlocked: () => active(generation),
    );
    if (!active(generation)) return;
    if (runtime.phase != NativeOfflineWorkspacePhase.ready) {
      throw StateError('Workspace unavailable');
    }
    scope = found;
    _admittedOwner = found.owner;
    unavailable = false;
    _hydrate();
    notifyListeners();
  }

  /// Caller has verified this owner from a fresh authenticated session response.
  /// This never enables custody or enrolls a device implicitly.
  Future<void> admitAuthenticated(String owner) {
    final generation = _generation;
    return _serial(() => _admitAuthenticated(owner, generation));
  }

  Future<void> _admitAuthenticated(String owner, int generation) async {
    if (!active(generation)) return;
    try {
      final state = await custody.readOwnerState(owner);
      if (!active(generation) || !state.enabled) return;
      _admittedOwner = owner;
      final admitted = await admission.admit(owner, state.epoch);
      if (!active(generation)) return;
      if (scope == null ||
          !scope!.same(admitted.scope) ||
          runtime.phase != NativeOfflineWorkspacePhase.ready) {
        await _open(admitted.scope, admitted.create, generation);
      }
      if (!active(generation) ||
          runtime.phase != NativeOfflineWorkspacePhase.ready) {
        return;
      }
      await admission.confirm(admitted.scope);
      if (!active(generation)) return;
      scope = admitted.scope;
      _published();
    } catch (_) {
      if (active(generation)) {
        unavailable = true;
        notifyListeners();
      }
    }
  }

  void bind(ReadWorkspaceController controller) {
    if (_controller == controller) return;
    _controller?.removeListener(_published);
    readinessDiagnostic?.clear();
    _controller = controller;
    _savedRevision = -1;
    controller.addListener(_published);
    _published();
  }

  void unbind(ReadWorkspaceController controller) {
    if (_controller != controller) return;
    controller.removeListener(_published);
    _controller = null;
    readinessDiagnostic?.clear();
  }

  /// Shows the copy saved on this device on the regular screen until the
  /// server's own list arrives. Never replaces a list that already loaded.
  void _hydrate() {
    final c = _controller, s = scope, saved = runtime.snapshot;
    if (c == null ||
        s == null ||
        saved == null ||
        c.hasLoaded ||
        c.locallyHydrated ||
        !c.signedIn ||
        saved.ownerId != s.owner) {
      return;
    }
    try {
      c.hydrateUnlocked(
        saved,
        owner: s.owner,
        install: s.install,
        epoch: s.epoch,
      );
    } catch (_) {}
  }

  void _published() {
    _hydrate();
    final c = _controller, s = scope, generation = _generation;
    if (c == null ||
        s == null ||
        !active(generation) ||
        c.loading ||
        !c.signedIn ||
        !c.hasLoaded ||
        c.locallyHydrated ||
        c.message.isNotEmpty ||
        c.store.ownerId != s.owner ||
        c.publishedRevision == _savedRevision) {
      return;
    }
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
    notifyListeners();
  }

  void localLockChanged() {
    if (!locallyUnlocked()) {
      lock();
    } else {
      unawaited(discover());
    }
  }

  void lock() {
    readinessDiagnostic?.clear();
    ++_generation;
    _discovery = null;
    scope = null;
    _savedRevision = -1;
    runtime.lock();
    if (!_disposed) notifyListeners();
  }

  Future<void> invalidate() {
    lock();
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
    _controller?.removeListener(_published);
    lock();
    super.dispose();
  }
}
