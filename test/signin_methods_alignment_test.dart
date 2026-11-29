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

Widget _app(Brightness b) => MaterialApp(
  theme: buildOtpandaTheme(b),
  home: RepaintBoundary(
    key: const Key('shot'),
    child: BrowserAccountPage(
      bridge: restored(),
      accountOnly: true,
      loginEnabled: true,
      clock: () => 100000,
      navigation: 'settings/account-security',
      phoneSignIn: Column(
        children: [
          PhoneSignInScannerEntry(onOpen: () {}),
          PhoneSignInEntry(onOpen: () {}),
        ],
      ),
    ),
  ),
);

void main() {
  setUpAll(_loadFonts);
  for (final b in Brightness.values) {
    for (final w in [320.0, 390.0]) {
      testWidgets('sign-in methods rows align: ${b.name} ${w.toInt()}', (
        t,
      ) async {
        t.view.physicalSize = Size(w, 900);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        await t.pumpWidget(_app(b));
        await t.pumpAndSettle();
        double left(Finder f) => t.getTopLeft(f).dx;
        final card = find.widgetWithText(Card, 'Sign-in methods').first;
        // Leading icons: scanner, phone, key, Google G.
        final icons = [
          find.descendant(
            of: card,
            matching: find.byIcon(Icons.qr_code_scanner),
          ),
          find.descendant(
            of: card,
            matching: find.byIcon(Icons.phonelink_lock),
          ),
          find.descendant(of: card, matching: find.byIcon(Icons.key_outlined)),
          find.descendant(of: card, matching: find.byType(Image)),
        ];
        for (final f in icons) {
          expect(f, findsOneWidget);
        }
        final x = icons.map(left).toList();
        expect(
          x.every((v) => (v - x.first).abs() < 0.5),
          isTrue,
          reason: 'icon x $x',
        );
        // Titles start at the same x.
        final titles =
            ['Sign in another device', 'Phone sign-in', 'Passkeys', 'Google']
                .map(
                  (s) =>
                      left(find.descendant(of: card, matching: find.text(s))),
                )
                .toList();
        expect(
          titles.every((v) => (v - titles.first).abs() < 0.5),
          isTrue,
          reason: 'title x $titles',
        );
        // The Google status stays on one line beside the button.
        expect(
          t
              .getSize(
                find.descendant(of: card, matching: find.text('Connected')),
              )
              .height,
          lessThan(24),
        );
        // Icons are the same size class (24 px box).
        final iconW = icons.map((f) => t.getSize(f).width).toList();
        expect(
          iconW.every((v) => (v - 24).abs() < 0.5),
          isTrue,
          reason: 'icon w $iconW',
        );
        // Chevrons (Phone sign-in, Passkeys) end at the same right edge.
        final chev = find.descendant(
          of: card,
          matching: find.byIcon(Icons.chevron_right),
        );
        // All four titles share one weight; icons use the theme accent,
        // which stays readable on the dark card.
        for (final title in [
          'Sign in another device',
          'Phone sign-in',
          'Passkeys',
          'Google',
        ]) {
          expect(
            t
                .widget<Text>(
                  find.descendant(of: card, matching: find.text(title)),
                )
                .style
                ?.fontWeight,
            FontWeight.w700,
            reason: title,
          );
        }
        expect(chev, findsNWidgets(2));
        final r = chev
            .evaluate()
            .map((e) => t.getTopRight(find.byWidget(e.widget)).dx)
            .toList();
        expect((r[0] - r[1]).abs() < 0.5, isTrue, reason: 'chevron x $r');
        // The Google mark decodes asynchronously; let it finish first.
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 300)),
        );
        await t.pump();
        await t.runAsync(() async {
          final img = await t
              .renderObject<RenderRepaintBoundary>(
                find.byKey(const Key('shot')),
              )
              .toImage(pixelRatio: 1.5);
          final d = await img.toByteData(format: ui.ImageByteFormat.png);
          Directory('build/test-evidence').createSync(recursive: true);
          File('build/test-evidence/signin-methods-${b.name}-${w.toInt()}.png')
              .writeAsBytesSync(d!.buffer.asUint8List());
        });
      });
    }
  }
}
