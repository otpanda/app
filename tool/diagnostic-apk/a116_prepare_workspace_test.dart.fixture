import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_workspace_sync_mount.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/secret_store.dart';
import 'package:otpanda_client/offline_totp/workspace_metadata_transport.dart';
import 'package:otpanda_client/session_contract.dart';

import '../offline_totp/fake_seed_custody.dart';

const owner = 'synthetic';
const install = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const fixtureTime = 1797400000000;

// Synthetic deterministic wrapping bytes only. Never a real or user key.
class _FixtureKeys implements SecretStore {
  @override
  String get kind => 'fixture';
  @override
  Future<Uint8List?> read(String name) async =>
      Uint8List.fromList(List<int>.generate(32, (i) => i + 30));
  @override
  Future<Uint8List> createIfAbsent(String name, Uint8List data) async =>
      read(name) as Future<Uint8List>;
  @override
  Future<void> delete(String name) async {}
}

void main() {
  test('prepare a synthetic admitted a1.16 workspace for tests', () async {
    final path = Platform.environment['OTP579_DB'];
    expect(path, isNotNull);
    expect(File(path!).existsSync(), isFalse);
    final runtime = NativeOfflineWorkspaceRuntime(clock: () => fixtureTime);
    final mount = NativeWorkspaceSyncMount(
      runtime: runtime,
      request: (_, _) async => const WorkspaceMetadataReply(503, '{}'),
    );
    try {
      await runtime.open(
        keys: _FixtureKeys(),
        custody: FakeSeedCustody(),
        namespace: 'fixture',
        path: path,
        owner: owner,
        install: install,
        epoch: 0,
        admittedFreshWorkspace: true,
        stillLocallyUnlocked: () => true,
      );
      expect(runtime.phase, NativeOfflineWorkspacePhase.ready);
      runtime.publishAuthenticated(
        NativeWorkspaceSnapshot(
          ownerId: owner,
          installId: install,
          epoch: 0,
          savedAtMs: fixtureTime,
          entries: const [
            ManagedEntry('entry', 'Mail fixture', '', true, true),
          ],
          codes: const [],
          sources: const [],
          unassigned: const [],
        ),
      );
      mount.observeOrganization(
        jsonEncode({
          'revision': 4,
          'tags': <Object?>[],
          'entries': [
            {'entryId': 'entry', 'pinned': true, 'tagIds': <Object?>[]},
          ],
        }),
      );
      expect(mount.savedOrganizationBody(), isNotNull);
    } finally {
      mount.dispose();
      runtime.dispose();
    }
  });
}
