import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/native/native_offline_enrollment.dart';
import 'package:otpanda_client/native/native_offline_setting.dart';
import 'package:otpanda_client/offline_totp/seed_enrollment_coordinator.dart';
import 'package:otpanda_client/offline_totp/seed_sync_channel.dart';

import '../offline_totp/fake_seed_custody.dart';
import '../offline_totp/seed_enrollment_coordinator_test.dart'
    show FakeNative, FakeApi, FakePasskey;

/// The toggle reflects locally-known state and never opens a passkey prompt
/// on its own: ON runs setup (fresh verification inside), OFF asks once and
/// then deletes every offline key.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('otpanda.seedSync.settingTest');
  final erased = <Map<Object?, Object?>>[];

  NativeOfflineEnrollment make() => NativeOfflineEnrollment(
    enrollment: SeedEnrollmentCoordinator(
      native: FakeNative(),
      api: FakeApi(),
      passkey: FakePasskey(),
      isCurrent: (_) async => true,
    ),
    custody: FakeSeedCustody(),
    sync: SeedSyncChannel(channel),
    isCurrent: (_) async => true,
    installId: () async => 'I' * 43,
  );

  setUp(() {
    erased.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'syncErase') {
            erased.add(call.arguments as Map<Object?, Object?>);
            return {
              'seedsPurged': true,
              'keyDeleted': true,
              'epoch': 1,
              'retiredThrough': 0,
            };
          }
          if (call.method == 'syncEnrollmentJournal') return null;
          throw UnimplementedError(call.method);
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  SwitchListTile toggle(WidgetTester t) =>
      t.widget<SwitchListTile>(find.byKey(const Key('offline-setting-toggle')));

  Future<void> pump(WidgetTester t, NativeOfflineEnrollment c) => t.pumpWidget(
    MaterialApp(
      home: Scaffold(body: NativeOfflineSetting(enrollment: c)),
    ),
  );

  testWidgets('toggle is on when setup is confirmed', (t) async {
    await t.runAsync(() async {
      final c = make();
      c.bindOwner('owner');
      await c.setUp();
      await pump(t, c);
      expect(toggle(t).value, isTrue);
      expect(toggle(t).onChanged, isNotNull);
      c.dispose();
    });
  });

  testWidgets('toggling on starts setup', (t) async {
    await t.runAsync(() async {
      final c = make();
      c.bindOwner('owner');
      await pump(t, c);
      expect(toggle(t).value, isFalse);
      await t.tap(find.byKey(const Key('offline-setting-toggle')));
      await Future<void>.delayed(Duration.zero);
      await t.pump();
      expect(c.confirmed, isTrue);
      c.dispose();
    });
  });

  testWidgets('toggling off asks first, cancel keeps keys', (t) async {
    await t.runAsync(() async {
      final c = make();
      c.bindOwner('owner');
      await c.setUp();
      await pump(t, c);
      await t.tap(find.byKey(const Key('offline-setting-toggle')));
      await t.pumpAndSettle();
      expect(find.text('Turn off offline codes?'), findsOneWidget);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(erased, isEmpty);
      expect(c.confirmed, isTrue);
      expect(toggle(t).value, isTrue);
      c.dispose();
    });
  });

  testWidgets('confirming off deletes every offline key', (t) async {
    await t.runAsync(() async {
      final c = make();
      c.bindOwner('owner');
      await c.setUp();
      await pump(t, c);
      await t.tap(find.byKey(const Key('offline-setting-toggle')));
      await t.pumpAndSettle();
      await t.tap(find.text('Delete offline keys'));
      await Future<void>.delayed(Duration.zero);
      await t.pumpAndSettle();
      expect(erased, hasLength(1));
      expect(erased.single['trigger'], 'disable');
      expect(
        find.text('Offline codes are off on this device.'),
        findsOneWidget,
      );
      expect(c.confirmed, isFalse);
      expect(toggle(t).value, isFalse);
      c.dispose();
    });
  });

  testWidgets('toggle is disabled with no signed-in account', (t) async {
    final c = make();
    await pump(t, c);
    expect(toggle(t).onChanged, isNull);
    c.dispose();
  });
}
