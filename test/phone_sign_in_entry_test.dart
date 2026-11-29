import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/native/native_devices.dart';

import 'settings_hub_test.dart' show restored;

bool _fonts = false;
Future<void> _loadFonts() async {
  if (_fonts || !Platform.isLinux) return;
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
  final icons = FontLoader('MaterialIcons')
    ..addFont(
      Future.value(
        ByteData.sublistView(File('${root.path}/$rel').readAsBytesSync()),
      ),
    );
  await icons.load();
  _fonts = true;
}

Widget _app(
  Brightness b, {
  required Widget? entry,
  String route = 'settings/account-security',
}) => MaterialApp(
  theme: buildOtpandaTheme(b),
  home: RepaintBoundary(
    key: const Key('shot'),
    child: BrowserAccountPage(
      bridge: restored(),
      accountOnly: true,
      loginEnabled: true,
      clock: () => 100000,
      navigation: route,
      phoneSignIn: entry,
    ),
  ),
);

void main() {
  testWidgets(
    'Account & security > Sign-in methods shows Phone sign-in as a tile; tapping opens it',
    (t) async {
      var opened = 0;
      t.view.physicalSize = const Size(390, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        _app(Brightness.light, entry: PhoneSignInEntry(onOpen: () => opened++)),
      );
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('phone-sign-in-entry')), findsOneWidget);
      expect(find.text('Phone sign-in'), findsOneWidget);
      final card = find.ancestor(
        of: find.byKey(const ValueKey('phone-sign-in-entry')),
        matching: find.byType(Card),
      );
      expect(
        find.descendant(of: card, matching: find.text('Sign-in methods')),
        findsOneWidget,
      );
      expect(find.byType(FloatingActionButton), findsNothing);
      await t.tap(find.byKey(const ValueKey('phone-sign-in-entry')));
      expect(opened, 1);
    },
  );

  testWidgets(
    'the entry is only in the Sign-in methods section: not on the hub or the codes list, and never a floating action',
    (t) async {
      t.view.physicalSize = const Size(390, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      for (final r in ['settings', 'codes']) {
        await t.pumpWidget(
          _app(
            Brightness.light,
            entry: PhoneSignInEntry(onOpen: () {}),
            route: r,
          ),
        );
        await t.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('phone-sign-in-entry')),
          findsNothing,
          reason: r,
        );
        expect(
          find.byType(FloatingActionButton).evaluate().where((e) {
            final w = e.widget as FloatingActionButton;
            return w.heroTag == 'phone-sign-in';
          }),
          isEmpty,
          reason: r,
        );
      }
    },
  );

  testWidgets(
    'without the entry (not native) the account page shows no phone tile',
    (t) async {
      t.view.physicalSize = const Size(390, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(_app(Brightness.light, entry: null));
      await t.pumpAndSettle();
      expect(find.text('Phone sign-in'), findsNothing);
    },
  );

  test('the native root no longer builds a floating Phone sign-in button', () {
    final src = File('lib/native/native_root_io.dart').readAsStringSync();
    expect(src.contains('FloatingActionButton'), isFalse);
    expect(src.contains("'phone-sign-in'"), isFalse);
    expect(src.contains('PhoneSignInEntry'), isFalse);
    expect(src.contains('PhoneSignInScannerEntry'), isTrue);
    expect(src.contains('PhoneSigninInstantScanner'), isTrue);
  });

  for (final b in Brightness.values) {
    for (final w in [320.0, 390.0]) {
      testWidgets('pixels ${b.name} $w', (t) async {
        await _loadFonts();
        t.view.physicalSize = Size(w, 760);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        await t.pumpWidget(_app(b, entry: PhoneSignInEntry(onOpen: () {})));
        await t.pumpAndSettle();
        await t.runAsync(() async {
          final bd = t.renderObject<RenderRepaintBoundary>(
            find.byKey(const Key('shot')),
          );
          final img = await bd.toImage(pixelRatio: 1.5);
          final d = await img.toByteData(format: ui.ImageByteFormat.png);
          Directory('/tmp/shots').createSync(recursive: true);
          File('/tmp/shots/phone-entry-${b.name}-${w.toInt()}.png')
              .writeAsBytesSync(Uint8List.view(d!.buffer));
        });
      });
    }
  }
}
