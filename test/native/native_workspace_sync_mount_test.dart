import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_workspace_sync_mount.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/workspace_metadata_transport.dart';

void main() {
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
