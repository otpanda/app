import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_workspace_admission.dart';
import 'package:otpanda_client/native/native_workspace_coordinator.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/offline_totp/secret_store.dart';

import 'fake_seed_custody.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'blur stops old provisioning and old recovery without losing staged adds',
    () async {
      const owner = 'synthetic-owner';
      final install = 'I' * 43;
      final dir = Directory.systemTemp.createTempSync('focus-pending-');
      addTearDown(() => dir.deleteSync(recursive: true));
      var stamp = 0, foreground = true;
      final runtime = NativeOfflineWorkspaceRuntime(
        clock: () => 59000,
        foregroundGeneration: () => stamp,
      );
      addTearDown(runtime.dispose);
      final custody = FakeSeedCustody();
      const channel = MethodChannel('test/pending-focus');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final scope = {
        'owner': owner,
        'install': install,
        'epoch': 0,
        'namespace': 'focus',
        'path': '${dir.path}/db',
      };
      var admitted = true, discoveries = 0;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => switch (call.method) {
          'admit' => {'scope': scope, 'createAllowed': true},
          'confirm' => {'scope': scope},
          'discover' => () {
            discoveries++;
            return admitted
                ? {
                    'status': 'ready',
                    'scope': scope,
                    'reason': null,
                    'createAllowed': false,
                  }
                : {
                    'status': 'unavailable',
                    'scope': null,
                    'reason': 'DISABLED',
                    'createAllowed': false,
                  };
          }(),
          _ => throw UnsupportedError(call.method),
        },
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final coordinator = NativeWorkspaceCoordinator(
        admission: NativeWorkspaceAdmission(channel: channel),
        custody: custody,
        keys: FakeSecretStore(),
        runtime: runtime,
        locallyUnlocked: () => foreground,
        foregroundGeneration: () => stamp,
      );
      addTearDown(coordinator.dispose);
      await coordinator.admitAuthenticated(owner);
      expect(coordinator.scope?.owner, owner);
      runtime.publishAuthenticated(
        NativeWorkspaceSnapshot(
          ownerId: owner,
          installId: install,
          epoch: 0,
          savedAtMs: 59000,
          entries: [],
          codes: [],
          sources: [],
          unassigned: [],
        ),
      );
      final firstStarted = Completer<void>(), finishFirst = Completer<void>();
      var provisions = 0;
      custody.afterProvision = () async {
        if (++provisions == 1) {
          firstStarted.complete();
          await finishFirst.future;
        }
      };
      List<String>? staged;
      final add = runtime.addKeysOffline([
        for (var i = 1; i <= 2; i++)
          OtpAccount(
            issuer: 'Synthetic $i',
            accountName: 'Fixture $i',
            secret: Uint8List.fromList(List.filled(20, i)),
          ),
      ], onStaged: (ids) => staged = ids);
      await firstStarted.future.timeout(const Duration(seconds: 3));
      final pending = staged!.toSet();
      expect(runtime.pendingAddIds, pending);
      foreground = false;
      stamp++;
      finishFirst.complete();
      expect(await add, isTrue, reason: 'encrypted pending records were kept');
      expect(provisions, 1, reason: 'nothing else may provision in background');
      foreground = true;
      expect(runtime.pendingAddIds, pending);
      expect(custody.entries(owner).toSet(), {staged!.first});

      final catalogStarted = Completer<void>(),
          finishCatalog = Completer<void>();
      custody.afterReadCatalog = () async {
        if (!catalogStarted.isCompleted) {
          catalogStarted.complete();
          await finishCatalog.future;
        }
      };
      final oldRestore = runtime.restorePendingCustody();
      await catalogStarted.future.timeout(const Duration(seconds: 3));
      foreground = false;
      stamp++;
      foreground = true;
      finishCatalog.complete();
      await oldRestore;
      expect(
        provisions,
        1,
        reason: 'a stale restore cannot dispatch even after refocus',
      );
      expect(runtime.pendingAddIds, pending);

      admitted = false;
      await coordinator.discover();
      expect(discoveries, 1);
      expect(provisions, 1, reason: 'foreground alone is not native authority');
      admitted = true;
      await coordinator.discover();
      expect(discoveries, 2);
      expect(
        provisions,
        2,
        reason: 'only the missing key is provisioned on fresh authority',
      );
      expect(custody.entries(owner).toSet(), pending);
      expect(
        runtime.pendingAddIds,
        pending,
        reason: 'local recovery is not a server acknowledgement',
      );
      expect(runtime.snapshot!.entries.map((e) => e.id).toSet(), pending);
    },
  );
}
