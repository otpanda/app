import 'dart:async';

import 'package:flutter/rendering.dart';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/app_theme.dart' show buildOtpandaTheme;
import 'package:otpanda_client/native/native_offline_enrollment.dart';
import 'package:otpanda_client/native/native_offline_setting.dart';
import 'package:otpanda_client/native/offline_setup_progress.dart';
import 'package:otpanda_client/offline_totp/seed_enrollment_coordinator.dart';
import 'package:otpanda_client/offline_totp/seed_sync_channel.dart';
import 'package:otpanda_client/settings_hub.dart' show settingsCard;

import '../offline_totp/fake_seed_custody.dart';
import '../offline_totp/seed_enrollment_coordinator_test.dart'
    show FakeNative, FakeApi, FakePasskey;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('otpanda.seedSync.settingTest');
  final erased = <Map<Object?, Object?>>[];
  Completer<void>? eraseGate;

  NativeOfflineEnrollment make({
    FakeSeedCustody? custody,
    Future<bool> Function(String)? current,
    FakePasskey? passkey,
  }) => NativeOfflineEnrollment(
    enrollment: SeedEnrollmentCoordinator(
      native: FakeNative(),
      api: FakeApi(),
      passkey: passkey ?? FakePasskey(),
      isCurrent: (_) async => true,
    ),
    custody: custody ?? FakeSeedCustody(),
    sync: SeedSyncChannel(channel),
    isCurrent: current ?? (_) async => true,
    installId: () async => 'I' * 43,
  );

  setUp(() {
    erased.clear();
    eraseGate = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'syncErase') {
            erased.add(call.arguments as Map<Object?, Object?>);
            await eraseGate?.future;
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

  const subtitle =
      'Use your own authenticator codes offline. Shared codes still expire. '
      'Your operating system protects the encrypted copy on this device.';
  final toggle = find.byKey(const Key('offline-setting-toggle'));
  Future<void> pump(
    WidgetTester t,
    NativeOfflineEnrollment c, {
    Future<bool?> Function(String)? readiness,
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

  testWidgets(
    'root affordance notices update a mounted row without a parent rebuild',
    (t) async {
      final c = make()..bindOwner('owner');
      final source = ValueNotifier<NativeOfflineSettingAffordances>((
        canSetUp: false,
        canDisable: false,
      ));
      addTearDown(c.dispose);
      addTearDown(source.dispose);
      final sibling = ValueNotifier(false);
      addTearDown(sibling.dispose);
      var parentBuilds = 0;
      var reads = 0;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (_) {
                parentBuilds++;
                return Column(
                  children: [
                    ValueListenableBuilder<bool>(
                      valueListenable: sibling,
                      builder: (_, withdraw, child) {
                        if (withdraw) {
                          source.value = (canSetUp: false, canDisable: true);
                        }
                        return const SizedBox.shrink();
                      },
                    ),
                    NativeOfflineSetting(
                      enrollment: c,
                      affordances: (
                        changes: source,
                        read: () {
                          reads++;
                          return source.value;
                        },
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final builds = parentBuilds;
      bool interactive() => t.widget<SwitchListTile>(toggle).onChanged != null;
      expect(interactive(), isFalse);
      expect(switchValue(t), isFalse);
      source.value = (canSetUp: true, canDisable: false);
      await t.pumpAndSettle();
      expect(interactive(), isTrue);
      expect(switchValue(t), isFalse);
      expect(parentBuilds, builds);
      sibling.value = true;
      await t.pumpAndSettle();
      expect(interactive(), isFalse);
      expect(switchValue(t), isFalse);
      expect(parentBuilds, builds);
      await t.pumpWidget(const SizedBox());
      final before = reads;
      source.value = (canSetUp: true, canDisable: true);
      await t.pumpAndSettle();
      expect(reads, before);
      expect(t.takeException(), isNull);
    },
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
    final otherTile = find.widgetWithText(SwitchListTile, 'Device unlock');
    final otherRow = t.widget<SwitchListTile>(otherTile);
    final offlineSubtitle = find.descendant(
      of: toggle,
      matching: find.text(subtitle),
    );
    final otherSubtitle = find.byWidget(otherRow.subtitle!);
    expect(offlineSubtitle, findsOneWidget);
    expect(t.widget<Text>(offlineSubtitle).data, subtitle);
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
      await t.tap(find.text(subtitle));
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

  testWidgets('Off warning samples the current queue for each opening', (
    t,
  ) async {
    var pending = 1;
    var keys = true;
    final c = make()..bindOwner('owner');
    addTearDown(c.dispose);
    await t.runAsync(c.setUp);
    await pump(
      t,
      c,
      readiness: (_) async => true,
      pendingOfflineWork: () => pending,
      pendingOfflineKeys: () => keys,
    );
    await t.pumpAndSettle();
    await t.tap(toggle);
    await t.pumpAndSettle();
    expect(
      find.textContaining('1 change made on this device has'),
      findsOneWidget,
    );
    expect(find.textContaining('encrypted for upload only'), findsOneWidget);

    pending = 0;
    keys = false;
    await t.pump();
    expect(find.textContaining('encrypted for upload only'), findsOneWidget);
    await t.tap(find.byKey(const Key('offline-off-cancel')));
    await t.pumpAndSettle();
    await t.tap(toggle);
    await t.pumpAndSettle();
    expect(find.textContaining('not reached the server'), findsNothing);
    expect(find.byKey(const Key('offline-off-confirm')), findsOneWidget);
    expect(find.byKey(const Key('offline-off-sync')), findsNothing);
    expect(erased, isEmpty);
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

  final progress = find.byKey(const Key('offline-setting-progress'));

  testWidgets('large narrow row keeps the title whole and the control steady', (
    t,
  ) async {
    t.view.physicalSize = const Size(320, 840);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.runAsync(() async {
      final font = FontLoader('Figtree')
        ..addFont(rootBundle.load('assets/fonts/Figtree-400.ttf'));
      await font.load();
    });
    final gate = Completer<bool>();
    final c = make(
      current: (_) => gate.future,
      passkey: FakePasskey()..cancel = true,
    )..bindOwner('owner');
    addTearDown(c.dispose);
    await t.pumpWidget(
      MaterialApp(
        theme: buildOtpandaTheme(Brightness.dark),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(2)),
          child: child!,
        ),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: settingsCard('Protection', [
              NativeOfflineSetting(enrollment: c),
            ]),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final title = find.text('Offline authenticator codes');
    List<TextBox> wordBoxes() => t
        .renderObject<RenderParagraph>(title)
        .getBoxesForSelection(
          const TextSelection(baseOffset: 8, extentOffset: 21),
        );
    final label = find.bySemanticsLabel(RegExp('Offline authenticator codes'));
    final switchFinder = find.descendant(
      of: toggle,
      matching: find.byType(Switch),
    );
    expect(label, findsOneWidget);
    expect(
      t.getSemantics(label).getSemanticsData().hasAction(SemanticsAction.tap),
      isTrue,
    );
    expect(wordBoxes(), hasLength(1));
    final titleRect = t.getRect(title);
    final subtitleRect = t.getRect(find.text(subtitle));
    final center = t.getCenter(switchFinder);
    await t.tap(title);
    await t.pump();
    expect(toggle, findsNothing);
    expect(progress, findsOneWidget);
    expect(
      t.getSemantics(label).getSemanticsData().hasAction(SemanticsAction.tap),
      isFalse,
    );
    expect(wordBoxes(), hasLength(1));
    expect(t.getRect(title), titleRect);
    expect(t.getRect(find.text(subtitle)), subtitleRect);
    expect(t.getCenter(progress), center);
    gate.complete(true);
    await t.pumpAndSettle();
    expect(progress, findsNothing);
    expect(t.getCenter(switchFinder), center);
    expect(t.widget<Switch>(switchFinder).value, isFalse);
    expect(erased, isEmpty);
    expect(t.takeException(), isNull);
  });

  for (final succeeds in [true, false]) {
    testWidgets('On shows progress until setup settles: success=$succeeds', (
      t,
    ) async {
      final gate = Completer<bool>();
      final passkey = FakePasskey()..cancel = !succeeds;
      final c = make(current: (_) => gate.future, passkey: passkey)
        ..bindOwner('owner');
      addTearDown(c.dispose);
      await pump(t, c, readiness: (_) async => true);
      expect(switchValue(t), isFalse);
      final title = find.text('Offline authenticator codes');
      final topLeft = t.getTopLeft(title);
      expect(find.text(subtitle), findsOneWidget);
      await t.tap(toggle);
      await t.pump();
      expect(progress, findsOneWidget);
      expect(toggle, findsNothing);
      expect(t.getTopLeft(title), topLeft);
      expect(find.text(subtitle), findsOneWidget);
      expect(
        t.widget<CircularProgressIndicator>(progress).semanticsLabel,
        'Updating offline authenticator codes',
      );
      gate.complete(true);
      await t.pumpAndSettle();
      expect(progress, findsNothing);
      expect(switchValue(t), succeeds);
      if (!succeeds) {
        expect(
          find.textContaining('Offline setup did not finish'),
          findsOneWidget,
        );
      }
      expect(erased, isEmpty);
    });
  }

  testWidgets(
    'Off shows progress only after confirmation and until local completion',
    (t) async {
      final c = make()..bindOwner('owner');
      addTearDown(c.dispose);
      await t.runAsync(c.setUp);
      await pump(t, c, readiness: (_) async => true);
      await t.pumpAndSettle();
      expect(switchValue(t), isTrue);
      eraseGate = Completer<void>();
      await t.tap(toggle);
      await t.pumpAndSettle();
      expect(progress, findsNothing);
      await t.tap(find.byKey(const Key('offline-off-confirm')));
      await t.pump(const Duration(milliseconds: 300));
      expect(progress, findsOneWidget);
      expect(toggle, findsNothing);
      expect(erased, hasLength(1));
      eraseGate!.complete();
      await t.pumpAndSettle();
      expect(progress, findsNothing);
      expect(switchValue(t), isFalse);
    },
  );

  testWidgets('confirmed enrollment waits for the checked local result', (
    t,
  ) async {
    final proof = Completer<bool?>();
    final c = make()..bindOwner('owner');
    addTearDown(c.dispose);
    await pump(t, c, readiness: (_) => proof.future);
    await t.tap(toggle);
    await t.pump();
    expect(c.confirmed, isTrue);
    expect(c.busy, isFalse);
    expect(progress, findsOneWidget);
    expect(toggle, findsNothing);
    proof.complete(true);
    await t.pumpAndSettle();
    expect(progress, findsNothing);
    expect(switchValue(t), isTrue);
  });

  testWidgets(
    'setup with an unreadable catalog stops spinning, never guesses On',
    (t) async {
      final proof = Completer<bool?>();
      final c = make()..bindOwner('owner');
      addTearDown(c.dispose);
      await pump(t, c, readiness: (_) => proof.future);
      await t.tap(toggle);
      await t.pump(const Duration(seconds: 1));
      expect(progress, findsOneWidget);
      await t.pump(const Duration(seconds: 4));
      await t.pump();
      expect(progress, findsNothing);
      expect(switchValue(t), isFalse);
      proof.complete(null);
      await t.pumpAndSettle();
      expect(switchValue(t), isFalse);
    },
  );

  testWidgets('the row loads instead of claiming Off before the first read', (
    t,
  ) async {
    final c = make()..bindOwner('owner');
    addTearDown(c.dispose);
    await t.runAsync(c.setUp);
    final pending = Completer<bool?>();
    await pump(t, c, readiness: (_) => pending.future);
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
    expect(
      find.byKey(const Key('offline-setting-progress')),
      findsOneWidget,
      reason: 'no truth yet is a loading state, not Off',
    );
    expect(find.byType(SwitchListTile), findsNothing);
    pending.complete(true);
    await t.pumpAndSettle();
    expect(find.byKey(const Key('offline-setting-progress')), findsNothing);
    expect(switchValue(t), isTrue);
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

  group('setup progress', () {
    Future<void> pumpProgress(
      WidgetTester t,
      NativeOfflineEnrollment c,
      OfflineSetupProgressSource p,
    ) => t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NativeOfflineSetting(enrollment: c, setupProgress: p),
        ),
      ),
    );
    const spinner = Key('offline-setting-progress');
    const dialog = Key('offline-setup-dialog');

    testWidgets(
      'a running setup shows the spinner and the dialog the tap opened',
      (t) async {
        final c = make()..bindOwner('owner');
        final p = OfflineSetupProgressSource();
        addTearDown(c.dispose);
        addTearDown(p.dispose);
        await pumpProgress(t, c, p);
        expect(find.byKey(spinner), findsNothing);
        await t.runAsync(() async {
          await t.tap(toggle);
          await Future<void>.delayed(Duration.zero);
        });
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        // The tap opens the dialog itself. Waiting for a stage meant a pull
        // that never ran left the tap with no dialog, which is the report that
        // it sometimes does not show. The row keeps loading from the tap too, so
        // the switch never flickers back to off underneath it.
        expect(find.byKey(dialog), findsOneWidget);
        expect(find.text('Setting up offline codes'), findsOneWidget);
        expect(find.byKey(spinner), findsOneWidget);
        // The real order: the pull takes the request BEFORE it resets, then
        // begins. A reset that swallowed the request would open nothing.
        final expected = p.takeExpectation();
        p.reset();
        p.begin(expectedByUser: expected);
        p.listing(3);
        // A running setup spins, so this frame never settles: pump the route in.
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        expect(find.byKey(dialog), findsOneWidget);
        expect(find.textContaining('3 codes'), findsOneWidget);
        // Closing the dialog leaves the setup running.
        Navigator.of(t.element(find.byKey(dialog))).pop();
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        expect(find.byKey(dialog), findsNothing);
        expect(p.cancelRequested, isFalse);
        expect(p.running, isTrue);
        expect(find.byKey(spinner), findsOneWidget);
        p.finish();
        await t.pumpAndSettle();
        expect(find.byKey(spinner), findsNothing);
      },
    );

    testWidgets('a second setup starts from the beginning, not the last run', (
      t,
    ) async {
      // His a1.50 report: the dialog opened saying "Offline codes are ready"
      // while the passkey prompt was still waiting, because it read the
      // previous run's finished state.
      final c = make()..bindOwner('owner');
      final p = OfflineSetupProgressSource();
      addTearDown(c.dispose);
      addTearDown(p.dispose);
      await pumpProgress(t, c, p);
      // A completed routine setup leaves the source on its ready state without
      // ever opening the dialog.
      p.begin();
      p.listing(3);
      p.finish();
      await t.pump();
      expect(find.byKey(dialog), findsNothing);
      await t.runAsync(() async {
        await t.tap(toggle);
        await Future<void>.delayed(Duration.zero);
      });
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      expect(find.byKey(dialog), findsOneWidget);
      expect(find.text('Setting up offline codes'), findsOneWidget);
      expect(find.text('Offline codes are ready'), findsNothing);
      expect(find.byKey(const Key('offline-setup-cancel')), findsOneWidget);
    });

    testWidgets('the dialog keeps one width across its states', (t) async {
      // He reported the popup changing size as it moves between states.
      final c = make()..bindOwner('owner');
      final p = OfflineSetupProgressSource();
      addTearDown(c.dispose);
      addTearDown(p.dispose);
      await pumpProgress(t, c, p);
      await t.runAsync(() async {
        await t.tap(toggle);
        await Future<void>.delayed(Duration.zero);
      });
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      final starting = t.getSize(find.byKey(dialog)).width;
      final expected = p.takeExpectation();
      p.reset();
      p.begin(expectedByUser: expected);
      await t.pump();
      final verifying = t.getSize(find.byKey(dialog)).width;
      p.listing(3);
      await t.pump();
      final listing = t.getSize(find.byKey(dialog)).width;
      p.finish();
      await t.pump();
      final ready = t.getSize(find.byKey(dialog)).width;
      expect(verifying, starting);
      expect(listing, starting);
      expect(ready, starting);
    });

    testWidgets('the dialog opens on the tap itself, before any stage', (
      t,
    ) async {
      // His report: the popup sometimes never appeared. The tap is the thing he
      // did, so the dialog has to come from the tap and not from a stage of a
      // pull that may never run.
      final c = make()..bindOwner('owner');
      final p = OfflineSetupProgressSource();
      addTearDown(c.dispose);
      addTearDown(p.dispose);
      await pumpProgress(t, c, p);
      await t.runAsync(() async {
        await t.tap(toggle);
        await Future<void>.delayed(Duration.zero);
      });
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      expect(
        find.byKey(const Key('offline-setup-dialog')),
        findsOneWidget,
        reason: 'no stage has run yet, and the dialog is already there',
      );
    });

    testWidgets(
      'a setup that starts and finishes at once still shows its dialog',
      (t) async {
        // His report: sometimes the popup never appears. A setup with nothing
        // to fetch is over almost immediately, so the dialog has to open on the
        // request itself, not on a stage that may never come.
        final c = make()..bindOwner('owner');
        final p = OfflineSetupProgressSource();
        addTearDown(c.dispose);
        addTearDown(p.dispose);
        await pumpProgress(t, c, p);
        await t.runAsync(() async {
          await t.tap(toggle);
          await Future<void>.delayed(Duration.zero);
        });
        await t.pump();
        final expected = p.takeExpectation();
        p.reset();
        p.begin(expectedByUser: expected);
        p.finish();
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        expect(
          find.byKey(const Key('offline-setup-dialog')),
          findsOneWidget,
          reason:
              'the dialog he asked for appears even when nothing is fetched',
        );
      },
    );

    testWidgets(
      'a finished setup holds the row loading until the codes read back ready',
      (t) async {
        // The bug he reported: the setup saved the codes, the row went back to
        // Off until the readiness read caught up, and the switch flickered.
        final c = make()..bindOwner('owner');
        final p = OfflineSetupProgressSource();
        final changes = ValueNotifier<int>(0);
        addTearDown(c.dispose);
        addTearDown(p.dispose);
        addTearDown(changes.dispose);
        var ready = false;
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: NativeOfflineSetting(
                enrollment: c,
                setupProgress: p,
                readiness: (_) async => ready,
                readinessChanges: changes,
              ),
            ),
          ),
        );
        await t.pump();
        await t.pump(const Duration(milliseconds: 10));
        expect(switchValue(t), isFalse);
        await t.runAsync(() async {
          await t.tap(toggle);
          await Future<void>.delayed(Duration.zero);
        });
        await t.pump();
        final expected = p.takeExpectation();
        p.reset();
        p.begin(expectedByUser: expected);
        p.listing(3);
        p.saving(3);
        p.finish();
        await t.pump();
        await t.pump(const Duration(milliseconds: 10));
        // The setup is over and the codes are saved, but this device has not
        // read them back yet: the row must stay loading, not show Off.
        expect(
          find.byKey(const Key('offline-setting-progress')),
          findsOneWidget,
          reason: 'a finished setup holds the row until the codes read back',
        );
        ready = true;
        await t.runAsync(() async {
          changes.value++;
          await Future<void>.delayed(Duration.zero);
        });
        await t.pump();
        await t.pump(const Duration(milliseconds: 100));
        expect(find.byKey(const Key('offline-setting-progress')), findsNothing);
        expect(switchValue(t), isTrue);
      },
    );

    testWidgets('cancel in the dialog is the only thing that stops the setup', (
      t,
    ) async {
      final c = make()..bindOwner('owner');
      final p = OfflineSetupProgressSource();
      addTearDown(c.dispose);
      addTearDown(p.dispose);
      await pumpProgress(t, c, p);
      await t.runAsync(() async {
        await t.tap(toggle);
        await Future<void>.delayed(Duration.zero);
      });
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.byKey(spinner), findsOneWidget);
      final expected = p.takeExpectation();
      p.reset();
      p.begin(expectedByUser: expected);
      p.downloading(2);
      // The dialog's spinner keeps the tree moving; pump it in by hand.
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.byKey(dialog), findsOneWidget);
      await t.tap(find.byKey(const Key('offline-setup-cancel')));
      await t.pumpAndSettle();
      expect(p.cancelRequested, isTrue);
      expect(p.state.phase, OfflineSetupPhase.cancelled);
      expect(find.byKey(dialog), findsNothing);
      expect(find.byKey(spinner), findsNothing);
    });

    testWidgets('a setup that never announced leaves no dialog behind', (
      t,
    ) async {
      final c = make()..bindOwner('owner');
      final p = OfflineSetupProgressSource();
      addTearDown(c.dispose);
      addTearDown(p.dispose);
      await pumpProgress(t, c, p);
      await t.runAsync(() async {
        await t.tap(toggle);
        await Future<void>.delayed(Duration.zero);
      });
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.byKey(spinner), findsOneWidget);
      // Nothing was announced (an empty vault, or nothing to fetch): the pull
      // skips and drops the request, so no dialog appears and the row returns
      // to the switch.
      p.takeExpectation();
      p.reset();
      p.clearExpectation();
      // Bounded pumps: the row may still be finishing the toggle's own work,
      // and this test is about the dialog, not about when the spinner ends.
      await t.pump();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.byKey(dialog), findsNothing);
    });
  });
}
