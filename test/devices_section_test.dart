import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/native/native_devices.dart';
import 'package:otpanda_client/native/native_app_lock.dart';
import 'package:otpanda_client/recently_deleted.dart';
import 'package:otpanda_client/recovery_contract.dart';
import 'package:otpanda_client/session_contract.dart';

import 'recovery_ui_test.dart' show FakeRecovery, st;
import 'settings_hub_test.dart' show AccountBridge;

/// The real account bridge shape: account reads plus the recovery contract.
class _Bridge extends AccountBridge implements RecoveryBridge {
  bool failStatus = false;
  final rec = FakeRecovery(st());
  @override
  bool get recoveryAvailable => true;
  @override
  bool get enrolledClientApprovalAvailable => false;
  @override
  Future<RecoveryStatus> recoveryStatus() async {
    if (failStatus) throw Exception('unavailable');
    return rec.recoveryStatus();
  }

  @override
  Future<void> recoveryChange(RecoveryChange c) => rec.recoveryChange(c);
  @override
  Future<void> recoveryCancelRequest(String id) =>
      rec.recoveryCancelRequest(id);
  @override
  Future<void> emailRecoveryStart(String e) => rec.emailRecoveryStart(e);
  @override
  Future<DateTime> emailRecoveryVerify(String e, String c) =>
      rec.emailRecoveryVerify(e, c);
  @override
  Future<void> emailRecoverySendCompletionCode(String e) =>
      rec.emailRecoverySendCompletionCode(e);
  @override
  Future<void> emailRecoveryComplete(String e, String c) =>
      rec.emailRecoveryComplete(e, c);
}

/// The page's own restore path, with the bin endpoints the Recently deleted row
/// needs and a count of how often the entries list was actually read.
class _BinBridge extends _Bridge implements EntryBinBridge {
  int entryReads = 0;

  @override
  Future<SessionResponse> read(String path) async {
    if (path.endsWith('/entries')) entryReads++;
    return super.read(path);
  }

  @override
  Future<DeletedEntries> fetchDeletedEntries() async => DeletedEntries([
    DeletedEntry(
      id: 'dummy',
      label: 'Dummy',
      deletedAt: DateTime.fromMillisecondsSinceEpoch(1000, isUtc: true),
      expiresAt: DateTime.fromMillisecondsSinceEpoch(4000000000000, isUtc: true),
    ),
  ]);

  @override
  Future<void> restoreEntry(String entryId) async {}
}

class _Lock implements LocalLockPlatform {
  @override
  Future<bool> enabled() async => false;
  @override
  Future<bool> verify() async => true;
  @override
  Future<void> setEnabled(bool value) async {}
}

final lock = LocalLockController(_Lock());

Future<void> _fonts() async {
  for (final f in [
    ('Figtree', [400, 500, 600, 700]),
    ('BricolageGrotesque', [700, 800]),
  ]) {
    final l = FontLoader(f.$1);
    for (final w in f.$2) {
      l.addFont(
        Future.value(
          ByteData.sublistView(
            File('assets/fonts/${f.$1}-$w.ttf').readAsBytesSync(),
          ),
        ),
      );
    }
    await l.load();
  }
  var root = File(Platform.resolvedExecutable).parent;
  const rel = 'bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf';
  while (!File('${root.path}/$rel').existsSync()) {
    if (root.parent.path == root.path) {
      throw StateError('Flutter icon font not found');
    }
    root = root.parent;
  }
  await (FontLoader('MaterialIcons')..addFont(
        Future.value(
          ByteData.sublistView(File('${root.path}/$rel').readAsBytesSync()),
        ),
      ))
      .load();
}

Widget _app(
  Brightness b,
  String route, {
  bool entry = true,
  _Bridge? bridge,
  double? textScale,
}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: buildOtpandaTheme(b),
  builder: textScale == null
      ? null
      : (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
  home: RepaintBoundary(
    key: const Key('shot'),
    child: BrowserAccountPage(
      bridge: (bridge ?? _Bridge())
        ..status = 'restored'
        ..clockNow = 100000,
      accountOnly: true,
      loginEnabled: true,
      clock: () => 100000,
      navigation: route,
      localDeviceUnlockSetting: LocalLockSetting(controller: lock),
      phoneSignIn: entry ? PhoneSignInEntry(onOpen: () {}) : null,
    ),
  ),
);

void main() {
  setUpAll(() async {
    await _fonts();
    await lock.load();
  });

  testWidgets('offline keeps local device unlock usable only when ready', (
    t,
  ) async {
    t.view.physicalSize = const Size(390, 1500);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final lock = LocalLockController(_Lock());
    addTearDown(lock.dispose);
    final bridge = _Bridge()..status = 'session-paused';
    await t.pumpWidget(
      MaterialApp(
        home: BrowserAccountPage(
          bridge: bridge,
          accountOnly: true,
          localDeviceUnlockSetting: LocalLockSetting(controller: lock),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.text('Account & security').last);
    await t.pumpAndSettle();
    final unlock = find.ancestor(
      of: find.text('Device unlock'),
      matching: find.byType(SwitchListTile),
    );
    expect(find.byKey(const Key('settings-offline')), findsOneWidget);
    expect(t.widget<SwitchListTile>(unlock).onChanged, isNull);
    await lock.load();
    await t.pumpAndSettle();
    expect(t.widget<SwitchListTile>(unlock).value, isFalse);
    await t.tap(find.text('Device unlock'));
    await t.pumpAndSettle();
    expect(t.widget<SwitchListTile>(unlock).value, isTrue);
    final serverControl = find.byKey(const Key('settings-passkeys-row'));
    expect(serverControl.hitTestable(), findsNothing);
    expect(find.text('Email-only recovery'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('hub has no Devices & sessions entry', (t) async {
    t.view.physicalSize = const Size(390, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(_app(Brightness.light, 'settings'));
    await t.pumpAndSettle();
    expect(find.text('Account & security'), findsOneWidget);
    expect(find.text('Devices & sessions'), findsNothing);
  });

  for (final route in ['settings/account-security']) {
    testWidgets('$route: Devices & sessions is the last section of the page', (
      t,
    ) async {
      t.view.physicalSize = const Size(390, 1800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(_app(Brightness.light, route));
      await t.pumpAndSettle();
      double top(Finder f) => t.getTopLeft(f).dy;
      final signIn = top(find.text('Sign-in methods'));
      final protection = top(find.text('Protection'));
      final devices = top(find.text('Devices & sessions'));
      final unlock = top(find.text('Device unlock'));
      expect(protection, lessThan(unlock));
      expect(unlock, lessThan(devices));
      final phone = top(find.byKey(const ValueKey('phone-sign-in-entry')));
      final list = top(find.text('Web'));
      expect(find.text('Devices & sessions'), findsOneWidget);
      expect(find.text('Signed-in devices'), findsNothing);
      expect(signIn, lessThan(protection));
      expect(protection, lessThan(devices));
      expect(signIn, lessThan(phone));
      expect(phone, lessThan(protection));
      expect(devices, lessThan(list));
      // Nothing of the account page follows the device list.
      final section = t.getRect(find.byKey(const Key('devices-section')));
      for (final other in ['Sign-in methods', 'Protection']) {
        expect(t.getRect(find.text(other)).bottom, lessThan(section.top));
      }
    });
  }

  testWidgets('the server tag shows on this device whatever the local proof says', (
    t,
  ) async {
    t.view.physicalSize = const Size(390, 1500);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final bridge = _Bridge()
      ..status = 'restored'
      ..clockNow = 100000;
    bridge.rec.state = RecoveryStatus(
      escapeEnabled: false,
      blockedByGoogleProtection: false,
      delayDays: 7,
      passkeys: [],
      sessions: const [
        RecoverySession(
          'here',
          'android',
          1700000000000,
          null,
          true,
          worksOffline: true,
          name: 'Current phone',
        ),
        RecoverySession(
          'there',
          'android',
          1700000100000,
          null,
          false,
          worksOffline: true,
          name: 'Other phone',
        ),
      ],
      request: null,
    );
    final changes = ValueNotifier<int>(0);
    addTearDown(changes.dispose);
    bool? readiness;
    Completer<bool?>? held;
    var reads = 0;
    Future<bool?> read(String owner) {
      expect(owner, 'synthetic');
      reads++;
      return held?.future ?? Future.value(readiness);
    }

    Widget screen(String route) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildOtpandaTheme(Brightness.light),
      home: RepaintBoundary(
        key: const Key('shot'),
        child: BrowserAccountPage(
          bridge: bridge,
          workspaceEnabled: true,
          accountOnly: true,
          loginEnabled: true,
          clock: () => 100000,
          navigation: route,
          cachedOrganizationChanges: changes,
          offlineReadiness: read,
        ),
      ),
    );
    Finder badge(String name) => find.descendant(
      of: find.ancestor(of: find.text(name), matching: find.byType(ListTile)),
      matching: find.text('Works offline'),
    );
    final here = badge('Current phone');
    final there = badge('Other phone');
    await t.pumpWidget(screen('codes'));
    await t.pumpAndSettle();
    expect(reads, greaterThan(0));
    expect(find.byKey(const Key('offline-not-ready')), findsNothing);
    await t.pumpWidget(screen('settings/account-security'));
    await t.pumpAndSettle();
    expect(
      here,
      findsOneWidget,
      reason: 'unknown leaves the server badge alone',
    );
    expect(there, findsOneWidget);
    readiness = false;
    changes.value++;
    await t.pumpAndSettle();
    expect(
      here,
      findsOneWidget,
      reason: 'a local negative cannot hide the server row for this device',
    );
    expect(there, findsOneWidget);
    expect(find.byTooltip('Sign out this device'), findsOneWidget);
    await t.pumpWidget(screen('codes'));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('offline-not-ready')), findsOneWidget);
    await t.pumpWidget(screen('settings/account-security'));
    await t.pumpAndSettle();
    expect(here, findsOneWidget);
    expect(there, findsOneWidget);
    final staleRead = held = Completer<bool?>();
    changes.value++;
    await t.pump();
    expect(
      here,
      findsOneWidget,
      reason: 'a read in flight is not a new negative',
    );
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    readiness = true;
    held = null;
    staleRead.complete(false);
    await t.pumpAndSettle();
    expect(
      here,
      findsOneWidget,
      reason: 'a pre-focus negative cannot hide the current badge',
    );
    expect(there, findsOneWidget);
    expect(t.takeException(), isNull);
  });

  for (final (width, scale) in [(390.0, 1.0), (320.0, 2.0)]) {
    testWidgets(
      'offline device names and tags stay readable at $width/$scale',
      (t) async {
        t.view.physicalSize = Size(width, 1450);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        final b = _Bridge();
        b.rec.state = const RecoveryStatus(
          escapeEnabled: false,
          blockedByGoogleProtection: false,
          delayDays: 7,
          passkeys: [],
          sessions: [
            RecoverySession(
              'this',
              'android',
              1700000000000,
              null,
              true,
              worksOffline: true,
              name: 'Pixel 8a',
            ),
            RecoverySession(
              'other',
              'android',
              1700000100000,
              null,
              false,
              worksOffline: true,
              name: 'Samsung tablet',
            ),
          ],
          request: null,
        );
        await t.pumpWidget(
          _app(
            Brightness.light,
            'settings/account-security',
            bridge: b,
            textScale: scale,
          ),
        );
        await t.pumpAndSettle();
        final other = find.text('Samsung tablet');
        final signOut = find.byTooltip('Sign out this device');
        await t.ensureVisible(signOut);
        await t.pumpAndSettle();
        final tile = find.ancestor(of: other, matching: find.byType(ListTile));
        final badge = find.descendant(
          of: tile,
          matching: find.text('Works offline'),
        );
        final name = t.renderObject<RenderParagraph>(other);
        expect(
          name.getBoxesForSelection(
            const TextSelection(baseOffset: 0, extentOffset: 7),
          ),
          hasLength(1),
          reason: 'the word Samsung must not split to make room for the badge',
        );
        expect(t.getRect(tile).contains(t.getCenter(badge)), isTrue);
        if (scale == 2) {
          expect(t.getTopLeft(badge).dy, greaterThan(t.getTopLeft(other).dy));
        } else {
          final here = find.text('Pixel 8a');
          final currentTile = find.ancestor(
            of: here,
            matching: find.byType(ListTile),
          );
          final currentBadge = find.descendant(
            of: currentTile,
            matching: find.text('Works offline'),
          );
          expect(
            (t.getCenter(currentBadge).dy - t.getCenter(here).dy).abs(),
            lessThan(4),
          );
        }
        expect(signOut.hitTestable(), findsOneWidget);
        expect(t.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'many devices scroll and a failed recovery read preserves the phone entry and account controls',
    (t) async {
      t.view.physicalSize = const Size(320, 700);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final b = _Bridge();
      final old = b.rec.state;
      b.rec.state = RecoveryStatus(
        escapeEnabled: old.escapeEnabled,
        blockedByGoogleProtection: old.blockedByGoogleProtection,
        delayDays: old.delayDays,
        passkeys: old.passkeys,
        sessions: [
          for (var i = 0; i < 15; i++)
            RecoverySession('d$i', 'web', 1700000000000 + i, null, i == 0),
        ],
        request: null,
      );
      await t.pumpWidget(
        _app(Brightness.light, 'settings/account-security', bridge: b),
      );
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      await t.drag(find.byType(ListView).first, const Offset(0, -2200));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      final failed = _Bridge()..failStatus = true;
      await t.pumpWidget(
        _app(Brightness.light, 'settings/account-security', bridge: failed),
      );
      await t.pumpAndSettle();
      expect(find.text('Sign-in methods'), findsOneWidget);
      expect(find.byKey(const ValueKey('phone-sign-in-entry')), findsOneWidget);
      expect(find.text('Recovery settings could not load.'), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  for (final b in Brightness.values) {
    for (final w in [320.0, 390.0]) {
      testWidgets('pixels ${b.name} $w', (t) async {
        t.view.physicalSize = Size(w * 2, 900 * 2);
        t.view.devicePixelRatio = 2;
        addTearDown(t.view.reset);
        await t.pumpWidget(_app(b, 'settings/account-security'));
        await t.pumpAndSettle();
        await t.runAsync(() async {
          final img = await t
              .renderObject<RenderRepaintBoundary>(
                find.byKey(const Key('shot')),
              )
              .toImage(pixelRatio: 1);
          final d = await img.toByteData(format: ui.ImageByteFormat.png);
          Directory('build/test-evidence').createSync(recursive: true);
          File('build/test-evidence/devices-section-${b.name}-${w.toInt()}.png')
              .writeAsBytesSync(Uint8List.view(d!.buffer));
        });
      });
    }
  }
  testWidgets('a restore is read when Codes comes back, not dropped by the window', (
    t,
  ) async {
    t.view.physicalSize = const Size(390, 1500);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final bridge = _BinBridge()
      ..status = 'restored'
      ..clockNow = 100000;
    bridge.rec.state = RecoveryStatus(
      escapeEnabled: false,
      blockedByGoogleProtection: false,
      delayDays: 7,
      passkeys: [],
      sessions: const [
        RecoverySession(
          'here',
          'android',
          1700000000000,
          null,
          true,
          worksOffline: true,
          name: 'Current phone',
        ),
      ],
      request: null,
    );
    final route = ValueNotifier<String>('settings/recently-deleted');
    addTearDown(route.dispose);
    await t.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildOtpandaTheme(Brightness.light),
        home: ValueListenableBuilder<String>(
          valueListenable: route,
          builder: (context, r, child) => BrowserAccountPage(
            bridge: bridge,
            workspaceEnabled: true,
            accountOnly: true,
            loginEnabled: true,
            clock: () => 100000,
            navigation: r,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Dummy'), findsOneWidget);
    final before = bridge.entryReads;
    await t.tap(find.text('Restore'));
    await t.pumpAndSettle();
    // Back to Codes: the restore the page just made must be read here. On a1.37
    // this reads nothing, because the delete's own read closed the 15 s window
    // and the restore asked through refresh(), which honours it.
    route.value = 'codes';
    await t.pumpAndSettle();
    expect(
      bridge.entryReads,
      greaterThan(before),
      reason: 'the restore must be read when Codes returns',
    );
  });

}