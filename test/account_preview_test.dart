import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/main.dart';
import 'package:otpanda_client/account_preview.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/session_contract.dart';

class RouterBridge implements BrowserSessionBridge {
  @override
  final String status;
  final Completer<void> gate = Completer<void>();
  RouterBridge(this.status);
  @override
  Future<void> get ready => gate.future;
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
      const SessionResponse(401, '{}');
  @override
  Future<SessionResponse> organize(String method, String body) async =>
      const SessionResponse(401, '{}');
  @override
  Future<SessionResponse> copied(String id, int at) async =>
      const SessionResponse(401, '{}');
}

void main() {
  for (final status in [
    'signup-ready',
    'passkey-ready',
    'restored',
    'sign-in-required',
    'check-clock-or-restart',
  ]) {
    testWidgets('callback $status resumes account-only page exactly once', (
      tester,
    ) async {
      final bridge = RouterBridge(status);
      await tester.pumpWidget(
        MaterialApp(home: AccountEntryRouter(bridge: bridge)),
      );
      bridge.gate.complete();
      await tester.pumpAndSettle();
      expect(find.byType(BrowserAccountPage), findsOneWidget);
      final page = tester.widget<BrowserAccountPage>(
        find.byType(BrowserAccountPage),
      );
      expect(page.bridge, same(bridge));
      expect(page.loginEnabled && page.accountOnly, isTrue);
      expect(page.assignmentEnabled, isFalse);
      await tester.tap(find.text('Temporary demo'));
      await tester.pumpAndSettle();
      expect(find.text('Your codes'), findsOneWidget);
    });
  }
  testWidgets('workspace 401 cannot be overwritten by a stale bridge status', (
    tester,
  ) async {
    final bridge = RouterBridge('restored');
    await tester.pumpWidget(
      MaterialApp(home: AccountEntryRouter(bridge: bridge)),
    );
    bridge.gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('Welcome to OTPanda.'), findsOneWidget);
    expect(find.text('Temporary demo'), findsOneWidget);
    expect(find.text('No codes yet'), findsNothing);
  });
  for (final status in ['idle', 'unsupported']) {
    testWidgets(
      'ordinary $status visit shows account entry with separate demo',
      (tester) async {
        final bridge = RouterBridge(status);
        await tester.pumpWidget(
          MaterialApp(home: AccountEntryRouter(bridge: bridge)),
        );
        bridge.gate.complete();
        await tester.pumpAndSettle();
        expect(find.byType(BrowserAccountPage), findsOneWidget);
        expect(find.text('Temporary demo'), findsOneWidget);
      },
    );
  }
  testWidgets('disposed router never opens account route', (tester) async {
    final bridge = RouterBridge('signup-ready');
    await tester.pumpWidget(
      MaterialApp(home: AccountEntryRouter(bridge: bridge)),
    );
    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    bridge.gate.complete();
    await tester.pumpAndSettle();
    expect(find.byType(BrowserAccountPage), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'account action opens enabled auth-only account page, not preview setup',
    (tester) async {
      await tester.pumpWidget(const OTPandaApp());
      await tester.tap(find.text('Temporary demo'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Account & security'));
      await tester.pumpAndSettle();
      expect(find.text('Welcome to OTPanda.'), findsOneWidget);
      final page = tester.widget<BrowserAccountPage>(
        find.byType(BrowserAccountPage),
      );
      expect(page.loginEnabled, isTrue);
      expect(page.accountOnly, isTrue);
      expect(page.assignmentEnabled, isFalse);
      expect(find.byType(AccountSecurityPreview), findsNothing);
      expect(find.byType(TextField), findsNothing);
      // URL-driven navigation is owned by the host, not a pushed auth route.
      await tester.tap(find.text('Temporary demo'));
      await tester.pumpAndSettle();
      expect(find.text('Your codes'), findsOneWidget);
    },
  );
  testWidgets(
    'sample readiness and last-option warning do not claim enrollment',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: AccountSecurityPreview()),
      );
      expect(find.text('At risk of losing access'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Include a sample passkey'),
        250,
      );
      await tester.tap(find.text('Include a sample passkey'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('One example recovery option'),
        -250,
      );
      expect(find.text('One example recovery option'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Include a sample passkey'),
        250,
      );
      await tester.tap(find.text('Include a sample passkey'));
      await tester.pumpAndSettle();
      expect(find.text('No recovery option left'), findsOneWidget);
      await tester.tap(find.text('Keep option'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile).first).value,
        isTrue,
      );
      await tester.tap(find.text('Include a sample passkey'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove in preview'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile).first).value,
        isFalse,
      );
    },
  );
  testWidgets(
    'the sample confirmation cannot duplicate or change another preview',
    (t) async {
      t.view.physicalSize = const Size(390, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final out = Platform.environment['PREVIEW_PROOF_DIR'];
      if (out != null) {
        await t.runAsync(() async {
          for (final (name, path) in [
            ('Figtree', 'assets/fonts/Figtree-400.ttf'),
            (
              'MaterialIcons',
              '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
            ),
          ]) {
            final loader = FontLoader(name)
              ..addFont(File(path).readAsBytes().then(ByteData.sublistView));
            await loader.load();
          }
        });
      }
      final pixels = GlobalKey(), route = GlobalKey<NavigatorState>();
      Future<void> open() async {
        route.currentState!.push<void>(
          MaterialPageRoute(builder: (_) => const AccountSecurityPreview()),
        );
        await t.pumpAndSettle();
        final sample = find.text('Include a sample passkey');
        await t.scrollUntilVisible(sample, 240);
        await t.ensureVisible(sample);
        await t.pumpAndSettle();
      }

      await t.pumpWidget(
        RepaintBoundary(
          key: pixels,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            navigatorKey: route,
            theme: ThemeData(fontFamily: 'Figtree'),
            home: const Scaffold(),
          ),
        ),
      );
      await open();
      await t.tap(find.text('Include a sample passkey'));
      await t.pumpAndSettle();
      final change = t
          .widget<SwitchListTile>(find.byType(SwitchListTile).first)
          .onChanged!;
      change(false);
      change(false);
      await t.pumpAndSettle();
      expect(find.text('No recovery option left'), findsOneWidget);
      if (out != null) {
        await t.runAsync(() async {
          final image =
              await (pixels.currentContext!.findRenderObject()
                      as RenderRepaintBoundary)
                  .toImage();
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await Directory(out).create(recursive: true);
          await File('$out/sample-last-option-390.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }
      route.currentState!.pop();
      await t.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(
        t.widget<SwitchListTile>(find.byType(SwitchListTile).first).value,
        isTrue,
      );
      route.currentState!.pop();
      await t.pumpAndSettle();
      change(false);
      await open();
      expect(
        t.widget<SwitchListTile>(find.byType(SwitchListTile).first).value,
        isFalse,
      );
      expect(find.byType(AlertDialog), findsNothing);
    },
  );

  testWidgets('small screen security preview and warning stay usable', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(home: AccountSecurityPreview()));
    await tester.scrollUntilVisible(
      find.text('Include a sample Android device'),
      200,
    );
    await tester.ensureVisible(find.byType(SwitchListTile).last);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(SwitchListTile).last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byType(SwitchListTile).last);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(SwitchListTile).last);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Keep option'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
