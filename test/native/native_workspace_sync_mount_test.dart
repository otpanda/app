import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_workspace_sync_mount.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/workspace_metadata_transport.dart';
import 'package:otpanda_client/offline_totp/secret_store.dart';

import '../offline_totp/fake_seed_custody.dart';

void main() {
  test('logout drain blocks new writes and waits for an already queued writer', () async {
    final dir = Directory.systemTemp.createTempSync('logout-writer-fixture-');
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 59000);
    await runtime.open(keys: FakeSecretStore(), custody: FakeSeedCustody(),
      namespace: 'workspace', path: '${dir.path}/db', owner: 'owner', install: 'A' * 43,
      epoch: 0, admittedFreshWorkspace: true, stillLocallyUnlocked: () => true);
    final entered = Completer<void>(), response = Completer<WorkspaceMetadataReply>();
    final mount = NativeWorkspaceSyncMount(runtime: runtime,
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
      bootstrap: (_) { if (!entered.isCompleted) entered.complete(); return response.future; });
    try {
      await entered.future;
      expect(await mount.suspendAndDrainForConfirmedLogout(timeout: Duration.zero), isFalse);
      expect(runtime.phase, NativeOfflineWorkspacePhase.ready);
      expect(mount.queuePinned('old-entry', true), isFalse);
      expect(mount.running, isFalse);
      response.complete(const WorkspaceMetadataReply(503, '{}'));
      expect(await mount.suspendAndDrainForConfirmedLogout(timeout: const Duration(seconds: 2)), isTrue);
    } finally {
      mount.dispose(); runtime.dispose(); dir.deleteSync(recursive: true);
    }
  });

  test('sync stays stopped while the local workspace is locked', () {
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => 0);
    var calls = 0;
    final mount = NativeWorkspaceSyncMount(
      runtime: runtime,
      request: (path, body) async {
        calls++;
        return const WorkspaceMetadataReply(200, '{}');
      },
    );
    expect(runtime.syncStore, isNull);
    expect(mount.running, isFalse);
    mount.nudge();
    expect(calls, 0);
    mount.dispose();
    runtime.dispose();
  });
}
