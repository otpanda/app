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

  final toggle = find.byKey(const Key('offline-setting-toggle'));
  Future<void> pump(
    WidgetTester t,
    NativeOfflineEnrollment c, {
    Future<bool> Function(String)? readiness,
    ValueNotifier<int>? readinessChanges,
    int Function()? pendingOfflineWork,
    bool Function()? pendingOfflineKeys,
    Future<bool> Function()? discardPendingOfflineWork,
  }) => t.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: NativeOfflineSetting(
          enrollment: c,
          readiness: readiness,
          readinessChanges: readinessChanges,
          pendingOfflineWork: pendingOfflineWork,
          pendingOfflineKeys: pendingOfflineKeys,
          discardPendingOfflineWork: discardPendingOfflineWork,
        ),
      ),
    ),
  );

  bool switchValue(WidgetTester t) => t.widget<SwitchListTile>(toggle).value;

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
            body: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                children: [
                  NativeOfflineSetting(enrollment: c),
                  const SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text('Device unlock'),
                    subtitle: Text('Ask for your screen lock.'),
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
    final offlineRow = t.widget<SwitchListTile>(toggle);
    final otherTile = find.widgetWithText(SwitchListTile, 'Device unlock');
    final otherRow = t.widget<SwitchListTile>(otherTile);
    final offlineSubtitle = find.byWidget(offlineRow.subtitle!);
    final otherSubtitle = find.byWidget(otherRow.subtitle!);
    expect(t.getTopLeft(offlineSubtitle).dx, t.getTopLeft(otherSubtitle).dx);
    expect(
      t.getTopLeft(offlineSubtitle).dy - t.getBottomLeft(offline).dy,
      t.getTopLeft(otherSubtitle).dy - t.getBottomLeft(other).dy,
    );
    Finder switchIn(Finder row) =>
        find.descendant(of: row, matching: find.byType(Switch));
    expect(
      t.getRect(switchIn(toggle)).right,
      t.getRect(switchIn(otherTile)).right,
    );
    expect(t.getRect(toggle).right, lessThanOrEqualTo(304));
    expect(t.takeException(), isNull);
  });

  testWidgets('flipping on runs the verified setup; On once usable', (t) async {
    var ready = false;
    final changes = ValueNotifier(0);
    addTearDown(changes.dispose);
    final c = make()..bindOwner('owner');
    addTearDown(c.dispose);
    await pump(t, c, readiness: (_) async => ready, readinessChanges: changes);
    expect(c.confirmed, isFalse);
    expect(switchValue(t), isFalse);
    await t.runAsync(() async {
      await t.tap(find.textContaining('Your own saved authenticator codes'));
      await Future<void>.delayed(Duration.zero);
    });
    await t.pumpAndSettle();
    expect(c.confirmed, isTrue);
    expect(switchValue(t), isFalse, reason: 'setup alone is not usable codes');
    ready = true;
    changes.value++;
    await t.pumpAndSettle();
    expect(switchValue(t), isTrue);
    expect(erased, isEmpty);
  });

  testWidgets('no readiness signal: never On, even with confirmed setup', (
    t,
  ) async {
    final c = make()..bindOwner('owner');
    addTearDown(c.dispose);
    await t.runAsync(c.setUp);
    await pump(t, c);
    expect(c.confirmed, isTrue);
    expect(switchValue(t), isFalse);
    expect(erased, isEmpty);
  });

  testWidgets('turning off asks first; cancel keeps everything', (t) async {
    final c = make()..bindOwner('owner');
    addTearDown(c.dispose);
    await t.runAsync(c.setUp);
    await pump(t, c, readiness: (_) async => true, pendingOfflineWork: () => 0);
    await t.pumpAndSettle();
    expect(switchValue(t), isTrue);
    await t.tap(toggle);
    await t.pumpAndSettle();
    expect(find.text('Turn off offline codes?'), findsOneWidget);
    expect(find.textContaining('deletes every offline copy'), findsOneWidget);
    expect(find.text('Sync when online'), findsNothing);
    await t.tap(find.byKey(const Key('offline-off-cancel')));
    await t.pumpAndSettle();
    expect(erased, isEmpty);
    expect(c.confirmed, isTrue);
    expect(switchValue(t), isTrue);
  });

  testWidgets('confirming off deletes the offline copies on this device', (
    t,
  ) async {
    final c = make()..bindOwner('owner');
    addTearDown(c.dispose);
    await t.runAsync(c.setUp);
    await pump(t, c, readiness: (_) async => true, pendingOfflineWork: () => 0);
    await t.pumpAndSettle();
    await t.tap(toggle);
    await t.pumpAndSettle();
    await t.runAsync(() async {
      await t.tap(find.byKey(const Key('offline-off-confirm')));
      await Future<void>.delayed(Duration.zero);
    });
    await t.pumpAndSettle();
    expect(erased, hasLength(1));
    expect(c.confirmed, isFalse);
    expect(switchValue(t), isFalse);
  });

  testWidgets('unsynced changes get one whole-queue choice', (t) async {
    var discards = 0;
    final c = make()..bindOwner('owner');
    addTearDown(c.dispose);
    await t.runAsync(c.setUp);
    await pump(
      t,
      c,
      readiness: (_) async => true,
      pendingOfflineWork: () => 2,
      pendingOfflineKeys: () => true,
      discardPendingOfflineWork: () async {
        discards++;
        return true;
      },
    );
    await t.pumpAndSettle();
    await t.tap(toggle);
    await t.pumpAndSettle();
    expect(find.textContaining('2 changes'), findsOneWidget);
    expect(find.textContaining('encrypted for upload only'), findsOneWidget);
    // Sync when online: queue kept, OFF proceeds.
    await t.runAsync(() async {
      await t.tap(find.byKey(const Key('offline-off-sync')));
      await Future<void>.delayed(Duration.zero);
    });
    await t.pumpAndSettle();
    expect(discards, 0);
    expect(erased, hasLength(1));
    expect(switchValue(t), isFalse);
  });

  testWidgets('discard drops the queue then turns off', (t) async {
    var discards = 0;
    final c = make()..bindOwner('owner');
    addTearDown(c.dispose);
    await t.runAsync(c.setUp);
    await pump(
      t,
      c,
      readiness: (_) async => true,
      pendingOfflineWork: () => 1,
      discardPendingOfflineWork: () async {
        discards++;
        return true;
      },
    );
    await t.pumpAndSettle();
    await t.tap(toggle);
    await t.pumpAndSettle();
    expect(find.textContaining('1 change'), findsOneWidget);
    await t.runAsync(() async {
      await t.tap(find.byKey(const Key('offline-off-confirm')));
      await Future<void>.delayed(Duration.zero);
    });
    await t.pumpAndSettle();
    expect(discards, 1);
    expect(erased, hasLength(1));
  });

  testWidgets('a failed discard turns nothing off', (t) async {
    final c = make()..bindOwner('owner');
    addTearDown(c.dispose);
    await t.runAsync(c.setUp);
    await pump(
      t,
      c,
      readiness: (_) async => true,
      pendingOfflineWork: () => 1,
      discardPendingOfflineWork: () async => false,
    );
    await t.pumpAndSettle();
    await t.tap(toggle);
    await t.pumpAndSettle();
    await t.runAsync(() async {
      await t.tap(find.byKey(const Key('offline-off-confirm')));
      await Future<void>.delayed(Duration.zero);
    });
    await t.pumpAndSettle();
    expect(erased, isEmpty);
    expect(c.confirmed, isTrue);
    expect(find.textContaining('Nothing was turned off'), findsOneWidget);
  });

  testWidgets('setup is disabled with no signed-in account', (t) async {
    final c = make();
    addTearDown(c.dispose);
    await pump(t, c);
    expect(t.widget<SwitchListTile>(toggle).onChanged, isNull);
  });

  testWidgets('opted out: flipping on re-enables custody and enrolls fresh', (
    t,
  ) async {
    final custody = FakeSeedCustody();
    await custody.clearOwner('owner', epoch: 0);
    final c = make(custody: custody)..bindOwner('owner');
    addTearDown(c.dispose);
    await c.refresh();
    await pump(t, c, readiness: (_) async => true);
    expect(c.enabled, isFalse);
    expect(c.confirmed, isFalse);
    expect(switchValue(t), isFalse);
    expect(t.widget<SwitchListTile>(toggle).onChanged, isNotNull);
    await t.runAsync(() async {
      await t.tap(toggle);
      await Future<void>.delayed(Duration.zero);
    });
    await t.pumpAndSettle();
    final state = await custody.readOwnerState('owner');
    expect(state.enabled, isTrue, reason: 're-enable runs before enrollment');
    expect(c.confirmed, isTrue);
    expect(switchValue(t), isTrue);
    expect(erased, isEmpty);
  });
}
