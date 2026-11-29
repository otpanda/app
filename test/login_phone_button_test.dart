import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/auth_entry.dart';

import 'browser_account_test.dart' show Bridge;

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

Widget _app(Brightness b, void Function(bool) onPhone) => MaterialApp(
  theme: buildOtpandaTheme(b),
  home: RepaintBoundary(
    key: const Key('shot'),
    child: Scaffold(
      body: SingleChildScrollView(
        child: AuthEntry(
          bridge: Bridge(),
          status: 'idle',
          message: '',
          busy: false,
          run: (f) async {},
          onPhoneSignIn: onPhone,
        ),
      ),
    ),
  ),
);

void main() {
  setUpAll(_loadFonts);
  for (final b in Brightness.values) {
    for (final w in [320.0, 390.0]) {
      testWidgets(
        'phone button matches passkey button: ${b.name} ${w.toInt()}',
        (t) async {
          t.view.physicalSize = Size(w, 900);
          t.view.devicePixelRatio = 1;
          addTearDown(t.view.reset);
          bool? remembered;
          await t.pumpWidget(_app(b, (r) => remembered = r));
          await t.pumpAndSettle();
          Finder btn(String label) => find.ancestor(
            of: find.text(label),
            matching: find.byWidgetPredicate((x) => x is OutlinedButton),
          );
          final pass = btn('Sign in with a passkey');
          final create = btn('Create account with a passkey');
          final phone = btn('Sign in with your phone');
          expect(phone, findsOneWidget);
          expect(t.getSize(phone), t.getSize(pass));
          expect(t.getSize(phone), t.getSize(create));
          expect(t.getTopLeft(phone).dx, t.getTopLeft(pass).dx);
          OutlinedButton o(Finder f) => t.widget<OutlinedButton>(f);
          final sp = o(pass).style!, sh = o(phone).style!;
          expect(sh.shape?.resolve({}), sp.shape?.resolve({}));
          expect(sh.side?.resolve({}), sp.side?.resolve({}));
          expect(sh.minimumSize?.resolve({}), sp.minimumSize?.resolve({}));
          expect(
            t
                .getSize(
                  find.descendant(
                    of: phone,
                    matching: find.byIcon(Icons.phonelink_lock),
                  ),
                )
                .width,
            20,
          );
          await t.tap(phone);
          expect(remembered, isTrue);
          await t.runAsync(() async {
            final img = await t
                .renderObject<RenderRepaintBoundary>(
                  find.byKey(const Key('shot')),
                )
                .toImage(pixelRatio: 1.5);
            final d = await img.toByteData(format: ui.ImageByteFormat.png);
            Directory('build/test-evidence').createSync(recursive: true);
            File('build/test-evidence/login-phone-${b.name}-${w.toInt()}.png')
                .writeAsBytesSync(d!.buffer.asUint8List());
          });
        },
      );
    }
  }
}
