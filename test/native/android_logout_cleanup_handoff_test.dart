import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/android_logout_journal.dart';
import 'package:otpanda_client/native/native_logout_recovery.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const old = (
    owner: 'test-owner',
    install: 'test-install',
    device: 'test-device',
    epoch: 3,
    incarnation: 'test-incarnation',
    renewalFingerprint: 'test-fingerprint',
    seedKeyId: null,
  );
  const worker = MethodChannel('app.otpanda/logout-recovery');
  const credentials = MethodChannel('app.otpanda/native');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<String> events;
  String? holdAt;

  setUp(() {
    events = [];
    holdAt = null;
    messenger.setMockMethodCallHandler(worker, (call) async {
      if (call.method == 'logoutStartWorkspaceAccess') {
        expect(call.arguments, isEmpty);
      } else {
        expect(call.arguments, {'incarnation': old.incarnation});
      }
      events.add(call.method);
      return call.method != holdAt;
    });
    messenger.setMockMethodCallHandler(credentials, (call) async {
      expect(call.arguments, {'incarnation': old.incarnation});
      events.add(call.method);
      return 'complete';
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(worker, null);
    messenger.setMockMethodCallHandler(credentials, null);
  });

  test(
    'scope denial and wrapping drain precede writer close and exact removal',
    () async {
      final cleanup = AndroidLogoutRecoveryCleanup(
        closeOldWriter: (scope) async {
          expect(scope, old);
          events.add('closed');
          return true;
        },
      );
      expect(await cleanup.denyThenEraseExact(old), LogoutCleanupStep.complete);
      expect(
        await cleanup.finishCredentialsExact(old),
        LogoutCleanupStep.complete,
      );
      expect(events, [
        'logoutDeny',
        'logoutFenceWrappingWorker',
        'closed',
        'logoutRemoveAfterWriterClose',
        'logoutFinishCredentialAfterStorage',
      ]);
    },
  );

  test(
    'unsettled wrapping drain never reaches writer close or removal',
    () async {
      holdAt = 'logoutFenceWrappingWorker';
      final cleanup = AndroidLogoutRecoveryCleanup(
        closeOldWriter: (_) async => throw StateError('closed too soon'),
      );
      expect(await cleanup.denyThenEraseExact(old), LogoutCleanupStep.pending);
      expect(events, ['logoutDeny', 'logoutFenceWrappingWorker']);
    },
  );

  test(
    'startup uses a separate native process boundary before opening',
    () async {
      final cleanup = AndroidLogoutRecoveryCleanup(
        closeOldWriter: (_) async => false,
      );
      expect(await cleanup.coldWriterAbsent(old), isTrue);
      expect(await cleanup.beginWorkspaceAccess(), isTrue);
      holdAt = 'logoutColdWriterAbsent';
      expect(await cleanup.coldWriterAbsent(old), isFalse);
      expect(events, [
        'logoutColdWriterAbsent',
        'logoutStartWorkspaceAccess',
        'logoutColdWriterAbsent',
      ]);
    },
  );

  test('unsettled writer never reaches removal', () async {
    final cleanup = AndroidLogoutRecoveryCleanup(
      closeOldWriter: (_) async => false,
    );
    expect(await cleanup.denyThenEraseExact(old), LogoutCleanupStep.pending);
    expect(events, ['logoutDeny', 'logoutFenceWrappingWorker']);
  });
}
