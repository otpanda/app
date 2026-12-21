import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/main.dart';
import 'package:otpanda_client/transfer/transfer_pages.dart';

Future<void> _fonts() async {
  final root =
      Platform.environment['FLUTTER_ROOT'] ?? '/downloads/otpanda/flutter';
  final icons = FontLoader('MaterialIcons')
    ..addFont(
      Future.value(
        ByteData.sublistView(
          File(
            '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
          ).readAsBytesSync(),
        ),
      ),
    );
  await icons.load();
  final figtree = FontLoader('Figtree');
  for (final w in [400, 500, 600, 700]) {
    figtree.addFont(
      Future.value(
        ByteData.sublistView(
          File('assets/fonts/Figtree-$w.ttf').readAsBytesSync(),
        ),
      ),
    );
  }
  await figtree.load();
  final mono = FontLoader('CodeMono')
    ..addFont(
      Future.value(
        ByteData.sublistView(
          File('assets/fonts/CodeMono-Regular.ttf').readAsBytesSync(),
        ),
      ),
    );
  await mono.load();
}

void main() {
  for (final size in const [Size(1280, 800), Size(390, 844), Size(360, 800), Size(320, 640), Size(412, 900)]) {
    testWidgets(
      'import buttons sit side by side, right aligned, QR rightmost at ${size.width.toInt()} px',
      (tester) async {
        await tester.runAsync(_fonts);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = 1.3;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        addTearDown(tester.view.reset);
        final key = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: key,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: otpandaTheme(),
              home: Scaffold(
                body: TransferCodesPage(
                  onScanImport: () {},
                  onImportFile: () {},
                  onExport: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final file = tester.getRect(
          find.widgetWithText(OutlinedButton, 'Import file'),
        );
        final qr = tester.getRect(
          find.widgetWithText(FilledButton, 'Scan QR code'),
        );
        final card = tester.getRect(
          find
              .ancestor(
                of: find.text('Import codes'),
                matching: find.byType(Card),
              )
              .first,
        );
        expect(qr.right, lessThanOrEqualTo(card.right));
        expect(
          card.right - qr.right,
          lessThan(20),
          reason: 'QR is flush right inside the card padding',
        );
        expect(
          (file.center.dy - qr.center.dy).abs(),
          lessThan(1),
          reason: 'one row at every width',
        );
        expect(file.right, lessThan(qr.left));
        expect(find.text('Scan QR code'), findsOneWidget);
        expect(find.textContaining('or import a file'), findsOneWidget);
        expect(find.textContaining('No password-protected files.'), findsOneWidget);
        expect(
          tester.renderObject<RenderParagraph>(find.text('Scan QR code'))
              .didExceedMaxLines,
          isFalse,
        );
        expect(qr.left - file.right, closeTo(8, 0.5));
        if (size.width <= 400) {
          expect(
            file.left,
            greaterThan(card.left),
            reason: 'both buttons stay inside the card',
          );
        }
        final exportButton = tester.getRect(find.widgetWithText(OutlinedButton, 'Export'));
      expect(exportButton.right, closeTo(qr.right, 0.5), reason: 'Export is right aligned like the import buttons');
      final dir = Platform.environment['SHOTS'];
        if (dir != null) {
          await tester.runAsync(() async {
            final boundary =
                key.currentContext!.findRenderObject() as RenderRepaintBoundary;
            final image = await boundary.toImage();
            final bytes = await image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            File('$dir/import-${size.width.toInt()}.png')
                .writeAsBytesSync(bytes!.buffer.asUint8List());
          });
        }
      },
    );
  }
}
