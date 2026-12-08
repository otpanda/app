import 'dart:async';

import 'package:flutter/foundation.dart';

import '../offline_totp/durable_workspace_sync_store.dart';
import '../offline_totp/native_offline_workspace_runtime.dart';
import '../offline_totp/workspace_bootstrap.dart';
import '../offline_totp/workspace_metadata_transport.dart';
import '../offline_totp/workspace_sync_nudger.dart';
import '../offline_totp/workspace_sync_pump.dart';

/// Runs the offline edit upload while the local workspace is open. It starts
/// when the workspace becomes ready and unlocked, stops (without deleting any
/// queued edit) when it locks, and retries with backoff. With an empty queue it
/// does nothing.
final class NativeWorkspaceSyncMount {
  NativeWorkspaceSyncMount({
    required this.runtime,
    required this.request,
    this.bootstrap,
  }) {
    runtime.addListener(_changed);
    _changed();
  }
  final NativeOfflineWorkspaceRuntime runtime;
  final WorkspaceMetadataRequest request;

  /// Fetches the authenticated bootstrap. Null disables the fetch.
  final Future<WorkspaceMetadataReply> Function(String path)? bootstrap;
  WorkspaceSyncNudger? _nudger;
  DurableWorkspaceSyncStore? _store;

  /// Call after a local edit is queued, and on reconnect.
  void nudge() {
    final n = _nudger;
    if (n != null) unawaited(n.nudge());
  }

  void _changed() {
    final ready = runtime.syncStore;
    if (ready == null) {
      _stop();
      return;
    }
    if (_nudger != null && _store?.scope == ready.scope) return;
    _stop();
    final store = ready;
    final transport = WorkspaceMetadataTransport(
      request: request,
      expectedScope: () => store.scope,
      classify: contractRejectionClassifier,
      canEditOwnerFields: (id) {
        final snap = runtime.snapshot;
        if (snap == null) return false;
        return snap.entries.any((e) => e.id == id && e.manage);
      },
    );
    final pump = WorkspaceSyncPump(
      store,
      transport,
      admitted: (scope) =>
          runtime.syncStore?.scope == scope &&
          runtime.phase == NativeOfflineWorkspacePhase.ready,
    );
    _store = store;
    _nudger = WorkspaceSyncNudger(
      pump: pump,
      hasPending: () {
        try {
          return store.pending().isNotEmpty;
        } catch (_) {
          return false;
        }
      },
    );
    unawaited(_bootstrap(store));
    nudge();
  }

  Future<void> _bootstrap(DurableWorkspaceSyncStore store) async {
    final fetch = bootstrap;
    if (fetch == null) return;
    try {
      final reply = await fetch(WorkspaceBootstrap.path);
      // Drop the answer if the workspace changed or locked meanwhile.
      if (_store?.scope != store.scope || runtime.syncStore == null) return;
      if (reply.status != 200) return;
      final owner = runtime.snapshot?.ownerId;
      if (owner == null) return;
      final parsed = WorkspaceBootstrap.parse(reply.body, viewerId: owner);
      runtime.syncStore?.applyBootstrap(parsed);
    } catch (_) {
      // Offline or refused: the local copy and queue are left as they are.
    }
  }

  void _stop() {
    _nudger?.stop();
    _nudger = null;
    _store = null;
  }

  @visibleForTesting
  bool get running => _nudger != null;

  void dispose() {
    runtime.removeListener(_changed);
    _stop();
  }
}
