// Synthetic secrets only.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/offline_totp/google_migration.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/scanner_overlay.dart';
import 'package:otpanda_client/qr_camera.dart';
import 'package:otpanda_client/transfer/universal_scanner.dart';

List<String> twoPartExport() => encodeMigrationUris(
  [
    for (var i = 0; i < 3; i++)
      OtpAccount(
        issuer: 'Svc$i',
        accountName: 'a$i',
        secret: Uint8List.fromList(List.filled(20, 40 + i)),
      ),
  ],
  batchId: 91,
  perBatch: 1,
);

Future<void> loadFonts() async {
  for (final f in ['Figtree', 'BricolageGrotesque']) {
    final l = FontLoader(f);
    for (final w in f == 'Figtree' ? [400, 500, 600, 700] : [700, 800]) {
      l.addFont(
        Future.value(
          ByteData.sublistView(
            File('assets/fonts/$f-$w.ttf').readAsBytesSync(),
          ),
        ),
      );
    }
    await l.load();
  }
  final icons = FontLoader('MaterialIcons')
    ..addFont(
      Future.value(
        ByteData.sublistView(
          File(
            '${Platform.environment['FLUTTER_ROOT'] ?? '/downloads/otpanda/flutter'}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
          ).readAsBytesSync(),
        ),
      ),
    );
  await icons.load();
}

void main() {
  late void Function(String) feed;
  late void Function(QrCameraProblem) fail;
  final key = GlobalKey();

  Future<void> open(WidgetTester t, Size size) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      RepaintBoundary(
        key: key,
        child: MaterialApp(
          theme: otpandaTheme(),
          debugShowCheckedModeBanner: false,
          home: UniversalScannerPage(
            camera: (onText, onError) {
              feed = onText;
              fail = onError;
              return const ColoredBox(color: Color(0xFF3A4A44));
            },
          ),
        ),
      ),
    );
  }

  Future<void> shot(WidgetTester t, String name) async {
    final dir = Platform.environment['SCAN_SHOTS'];
    if (dir == null) return;
    await t.runAsync(() async {
      final b =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final img = await b.toImage();
      final data = await img.toByteData(format: ui.ImageByteFormat.png);
      File('$dir/$name.png').writeAsBytesSync(data!.buffer.asUint8List());
    });
  }

  setUpAll(loadFonts);

  testWidgets('desktop: the bar stays narrow and keeps only the instruction', (
    t,
  ) async {
    await open(t, const Size(1280, 800));
    final bar = t.getSize(find.byKey(const Key('scanner-instruction')));
    expect(bar.width, lessThanOrEqualTo(ScannerOverlay.maxWidth));
    expect(find.byKey(const Key('scanner-status')), findsNothing);
    await shot(t, 'desktop-initial');
    feed(twoPartExport()[0]);
    await t.pump();
    expect(find.byKey(const Key('scanner-status')), findsOneWidget);
    expect(
      find.textContaining('Scanned 1 of 3 Google export QR codes'),
      findsOneWidget,
    );
    // The instruction bar does not carry the progress text.
    expect(
      find.descendant(
        of: find.byKey(const Key('scanner-instruction')),
        matching: find.textContaining('Scanned'),
      ),
      findsNothing,
    );
    await shot(t, 'desktop-success');
  });

  testWidgets('mobile: success card above the bar stays until the next scan', (
    t,
  ) async {
    await open(t, const Size(390, 844));
    feed(twoPartExport()[0]);
    await t.pump();
    final card = t.getRect(find.byKey(const Key('scanner-status')));
    final bar = t.getRect(find.byKey(const Key('scanner-instruction')));
    expect(card.bottom, lessThanOrEqualTo(bar.top));
    expect(bar.width, greaterThan(300));
    await shot(t, 'mobile-success');
    // The card does not disappear on its own, even after a while.
    await t.pump(const Duration(seconds: 30));
    expect(
      find.textContaining('Scanned 1 of 3 Google export QR codes'),
      findsOneWidget,
    );
    expect(find.byKey(const Key('scanner-instruction')), findsOneWidget);
    // The next scan replaces it with the new count.
    feed(twoPartExport()[1]);
    await t.pump();
    expect(
      find.textContaining('Scanned 2 of 3 Google export QR codes'),
      findsOneWidget,
    );
    await t.pump(const Duration(seconds: 5));
  });

  testWidgets('errors stay on screen and are red', (t) async {
    await open(t, const Size(1280, 800));
    feed('hello');
    await t.pump();
    await t.pump(const Duration(seconds: 10));
    expect(
      find.text('That QR code is not an authenticator setup or export code.'),
      findsOneWidget,
    );
    await shot(t, 'desktop-error');
  });

  testWidgets('a removed or failed camera cannot change scanner progress', (
    t,
  ) async {
    await open(t, const Size(390, 844));
    final oldFeed = feed, oldFail = fail;
    final parts = twoPartExport();
    oldFeed(parts[0]);
    await t.pump();
    oldFail(QrCameraProblem.permissionDenied);
    oldFeed(parts[1]);
    await t.pump();
    expect(find.textContaining('Camera permission is off'), findsOneWidget);
    expect(find.textContaining('Scanned 1 of 3'), findsOneWidget);
    expect(find.textContaining('Scanned 2 of 3'), findsNothing);
    await t.pumpWidget(const SizedBox());
    oldFeed(parts[2]);
    oldFail(QrCameraProblem.unavailable);
    await t.pump();
    expect(t.takeException(), isNull);
  });
}
