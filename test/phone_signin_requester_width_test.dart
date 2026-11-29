import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/phone_signin_requester_page.dart';

void main() {
  setUpAll(() async {
    final f = FontLoader('Figtree');
    for (final w in [400, 500, 600, 700]) {
      f.addFont(
        File('assets/fonts/Figtree-$w.ttf')
            .readAsBytes()
            .then(ByteData.sublistView),
      );
    }
    await f.load();
    final title = FontLoader('BricolageGrotesque');
    for (final w in [700, 800]) {
      title.addFont(
        File('assets/fonts/BricolageGrotesque-$w.ttf')
            .readAsBytes()
            .then(ByteData.sublistView),
      );
    }
    await title.load();
  });
  for (final width in [390.0, 1600.0]) {
    testWidgets('phone requester retry stays centered and bounded at $width', (
      t,
    ) async {
      t.view.physicalSize = Size(width, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp(
          theme: buildOtpandaTheme(Brightness.dark),
          home: RepaintBoundary(
            key: const Key('capture'),
            child: PhoneSigninRequesterPage(
              start: () async =>
                  throw StateError('synthetic unreadable request'),
              restart: () async {},
              claim: () async {},
              watch: (_) => () {},
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final b = find.widgetWithText(FilledButton, 'Start again');
      final rect = t.getRect(b);
      expect(rect.width, lessThanOrEqualTo(512));
      expect(rect.center.dx, closeTo(width / 2, 1));
      expect(t.takeException(), isNull);
      await t.runAsync(() async {
        final image = await t
            .renderObject<RenderRepaintBoundary>(
              find.byKey(const Key('capture')),
            )
            .toImage();
        final d = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory('build/test-evidence').create(recursive: true);
        await File(
          'build/test-evidence/phone-requester-width-${width.toInt()}.png',
        ).writeAsBytes(d!.buffer.asUint8List());
        image.dispose();
      });
    });
  }
}
