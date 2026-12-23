import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/transfer/qr_view.dart';

void main() {
  testWidgets(
    'QR renderer clears a replaced symbol before drawing the new one',
    (t) async {
      final pixels = GlobalKey();
      Widget host(String value, {double size = 200}) => MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Scaffold(
          body: Center(
            child: RepaintBoundary(
              key: pixels,
              child: QrView(value, size: size),
            ),
          ),
        ),
      );
      CustomPainter? paint() => t
          .widget<CustomPaint>(
            find.descendant(
              of: find.byType(QrView),
              matching: find.byType(CustomPaint),
            ),
          )
          .painter;
      Future<void> waitPaint() async {
        for (var i = 0; i < 20 && paint() == null; i++) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await t.pump();
        }
        expect(paint(), isNotNull);
      }

      await t.pumpWidget(host('Fictional first QR'));
      await waitPaint();
      final first = paint();
      await t.pumpWidget(host('Fictional first QR', size: 230));
      expect(identical(paint(), first), isTrue);
      await t.pumpWidget(host('Fictional second QR', size: 230));
      expect(paint(), isNull);
      await waitPaint();
      expect(identical(first, paint()), isFalse);
      final path = Platform.environment['PREVIEW_PROOF_DIR'];
      if (path != null) {
        await t.runAsync(() async {
          final image =
              await (pixels.currentContext!.findRenderObject()
                      as RenderRepaintBoundary)
                  .toImage();
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await Directory(path).create(recursive: true);
          await File('$path/fictional-qr-230.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }
      await t.pumpWidget(host('Retired before drawing'));
      await t.pumpWidget(const SizedBox());
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await t.pump();
      expect(t.takeException(), isNull);
    },
  );
}
