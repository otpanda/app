import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/local_readiness_diagnostic.dart';
import 'package:otpanda_client/native/native_workspace_admission.dart';
import 'package:otpanda_client/native/native_workspace_coordinator.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/offline_totp/secret_store.dart';
import 'package:otpanda_client/read_workspace_controller.dart';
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

class _OfflineBridge implements BrowserSessionBridge {
  @override
  Future<void> get ready => Future<void>.value();
  @override
  String status = 'session-paused';
  @override
  Future<void> start(String mode) async {}
  @override
  Future<void> passkey() async {}
  @override
  void clear() {}
  @override
  void logout() {}
  @override
  Future<SessionResponse> read(String path) async =>
      const SessionResponse(503, '{}');
  @override
  Future<SessionResponse> organize(String method, String body) async =>
      const SessionResponse(503, '{}');
  @override
  Future<SessionResponse> copied(String entryId, int createdAt) async =>
      const SessionResponse(503, '{}');
}

class _Admission extends NativeWorkspaceAdmission {
  _Admission(this.path);
  final String path;
  int reads = 0;
  bool wrong = false;
  @override
  Future<NativeWorkspaceScope?> discover() async {
    reads++;
    return NativeWorkspaceScope.parse({
      'owner': owner,
      'install': install,
      'epoch': 0,
      'namespace': 'fixture',
      'path': wrong ? '$path-wrong' : path,
    });
  }
}

void main() {
  final fixture = Platform.environment['OTP579_DB']!;
  for (final state in [
    'ready',
    'missing seed',
    'wrong scope',
    'unanswered read',
    'retired read',
  ]) {
    test('diagnostic follows ordinary read: $state', () async {
      final dir = Directory.systemTemp.createTempSync('otp579-diagnostic-');
      final path = '${dir.path}/fixture.db';
      File(fixture).copySync(path);
      final admission = _Admission(path);
      final runtime = NativeOfflineWorkspaceRuntime(clock: () => fixtureTime);
      final controller = ReadWorkspaceController(
        bridge: _OfflineBridge(),
        clock: () => fixtureTime,
      );
      final custody = FakeSeedCustody();
      final diagnostic = LocalReadinessDiagnostic();
      final coordinator = NativeWorkspaceCoordinator(
        admission: admission,
        custody: custody,
        keys: _FixtureKeys(),
        runtime: runtime,
        locallyUnlocked: () => true,
        readinessDiagnostic: diagnostic,
      );
      addTearDown(() {
        coordinator.dispose();
        diagnostic.dispose();
        controller.dispose();
        runtime.dispose();
        dir.deleteSync(recursive: true);
      });
      coordinator.bind(controller);
      await custody.enableOwner(owner, epoch: 0);
      if (state != 'missing seed') {
        await custody.provision(
          ownerId: owner,
          entryId: 'entry',
          seedVersion: 1,
          algorithm: OtpAlgorithm.sha1,
          digits: 6,
          period: 30,
          seed: Uint8List(20)..fillRange(0, 20, 17),
          epoch: 0,
        );
      }
      await coordinator.discover();
      expect(controller.locallyHydrated, true);
      final entered = Completer<void>(), release = Completer<void>();
      if (state == 'wrong scope') admission.wrong = true;
      if (state == 'unanswered read' || state == 'retired read') {
        custody.beforeCatalog = () {
          if (!entered.isCompleted) entered.complete();
          return release.future;
        };
      }
      final before = admission.reads;
      final pending = coordinator.readLocalDisplay(owner);
      (bool?, bool?, bool?, bool?) flags() {
        final r = diagnostic.value.value;
        return (r.admission, r.workspace, r.seed, r.display);
      }

      if (state == 'unanswered read' || state == 'retired read') {
        await entered.future.timeout(const Duration(seconds: 1));
        expect(flags(), (true, true, null, null));
        if (state == 'retired read') coordinator.lock();
        release.complete();
      }
      final result = await pending;
      if (state == 'wrong scope') expect(admission.reads - before, 1);
      if (state == 'ready') expect(admission.reads - before, 2);
      expect(
        result?.codes.isNotEmpty ?? false,
        state == 'ready' || state == 'unanswered read',
      );
      expect(flags(), switch (state) {
        'ready' || 'unanswered read' => (true, true, true, true),
        'missing seed' => (true, true, false, false),
        'wrong scope' => (false, true, null, null),
        _ => (null, null, null, null),
      });
    });
  }
}
