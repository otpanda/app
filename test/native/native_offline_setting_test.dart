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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('otpanda.seedSync.settingTest');
  final erased = <Map<Object?, Object?>>[];

  NativeOfflineEnrollment make({FakeSeedCustody? custody}) =>
      NativeOfflineEnrollment(
        enrollment: SeedEnrollmentCoordinator(
          native: FakeNative(),
          api: FakeApi(),
          passkey: FakePasskey(),
          isCurrent: (_) async => true,
        ),
        custody: custody ?? FakeSeedCustody(),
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

  final setup = find.byKey(const Key('offline-setting-setup'));
  Future<void> pump(WidgetTester t, NativeOfflineEnrollment c) => t.pumpWidget(
    MaterialApp(
      home: Scaffold(body: NativeOfflineSetting(enrollment: c)),
    ),
  );

  testWidgets('aligns with Protection rows at narrow width and large text', (
    t,
  ) async {
    final c = make()..bindOwner('owner');
    addTearDown(c.dispose);
    t.view.physicalSize = const Size(320, 780);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.5)),
          child: Scaffold(
            body: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                children: [
                  NativeOfflineSetting(enrollment: c),
                  const SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('Device unlock'),
                    value: false,
                    onChanged: null,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    final offline = find.text('Offline authenticator codes');
    final other = find.text('Device unlock');
    expect(t.getTopLeft(offline).dx, t.getTopLeft(other).dx);
    expect(t.getRect(setup).right, lessThanOrEqualTo(304));
    expect(t.takeException(), isNull);
  });

  testWidgets('confirmed setup shows status but no destructive control', (
    t,
  ) async {
    final c = make()..bindOwner('owner');
    addTearDown(c.dispose);
    await t.runAsync(c.setUp);
    await pump(t, c);
    expect(
      find.text('Offline setup is complete on this device.'),
      findsOneWidget,
    );
    expect(find.byType(SwitchListTile), findsNothing);
    expect(find.text('Delete offline keys'), findsNothing);
    expect(setup, findsNothing);
    expect(erased, isEmpty);
  });

  testWidgets('setup is still an explicit action when not enrolled', (t) async {
    final c = make()..bindOwner('owner');
    addTearDown(c.dispose);
    await pump(t, c);
    expect(c.confirmed, isFalse);
    await t.runAsync(() async {
      await t.tap(setup);
      await Future<void>.delayed(Duration.zero);
    });
    await t.pumpAndSettle();
    expect(c.confirmed, isTrue);
    expect(
      find.text('Offline setup is complete on this device.'),
      findsOneWidget,
    );
    expect(erased, isEmpty);
  });

  testWidgets('setup is disabled with no signed-in account', (t) async {
    final c = make();
    addTearDown(c.dispose);
    await pump(t, c);
    expect(t.widget<TextButton>(setup).onPressed, isNull);
  });

  testWidgets('existing opt-out does not expose an unsafe restart', (t) async {
    final custody = FakeSeedCustody();
    await custody.clearOwner('owner', epoch: 0);
    final c = make(custody: custody)..bindOwner('owner');
    addTearDown(c.dispose);
    await c.refresh();
    await pump(t, c);
    expect(c.enabled, isFalse);
    expect(c.confirmed, isFalse);
    expect(
      find.text('Offline setup is complete on this device.'),
      findsNothing,
    );
    expect(find.byType(SwitchListTile), findsNothing);
    expect(t.widget<TextButton>(setup).onPressed, isNull);
    expect(erased, isEmpty);
  });
}
