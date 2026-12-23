import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/otp_notice.dart';
import 'package:otpanda_client/otpauth.dart';
import 'package:otpanda_client/phone_signin_qr.dart';
import 'package:otpanda_client/qr_camera.dart';
import 'package:otpanda_client/qr_scanner.dart';

void main() {
  const example = 'otpauth://totp/Example?secret=GEZDGNBVGY3TQOJQ';
  testWidgets('setup scanner warns for phone QR, correct setup returns once', (
    t,
  ) async {
    late void Function(String) text;
    OtpauthImport? picked;
    var returns = 0;
    final pixels = GlobalKey();
    t.view.physicalSize = const Size(390, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final out = kIsWeb ? null : Platform.environment['SCANNER_PROOF_DIR'];
    if (out != null) {
      await t.runAsync(() async {
        final font = FontLoader('Figtree')
          ..addFont(
            File('assets/fonts/Figtree-400.ttf')
                .readAsBytes()
                .then(ByteData.sublistView),
          );
        await font.load();
        final iconPath =
            '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf';
        final icons = FontLoader('MaterialIcons')
          ..addFont(File(iconPath).readAsBytes().then(ByteData.sublistView));
        await icons.load();
      });
    }
    await t.pumpWidget(
      RepaintBoundary(
        key: pixels,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: 'Figtree'),
          home: Builder(
            builder: (context) => Scaffold(
              body: FilledButton(
                child: const Text('Open scanner'),
                onPressed: () async {
                  picked = await Navigator.of(context).push<OtpauthImport>(
                    MaterialPageRoute(
                      builder: (_) => OtpauthScannerPage(
                        cameraBuilder: (onText, _) {
                          text = onText;
                          return const ColoredBox(color: Color(0xff213633));
                        },
                      ),
                    ),
                  );
                  returns++;
                },
              ),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('Open scanner'));
    await t.pumpAndSettle();
    text('["otpanda-phone-signin",1,"abcdefghijkl","otpda_${'A' * 55}"]');
    await t.pumpAndSettle();
    final notice = t.widget<OtpNotice>(find.byKey(const Key('scanner-status')));
    expect(notice.severity, OtpNoticeSeverity.warning);
    expect(notice.message, PhoneSigninQr.wrongScannerNotice);
    expect(returns, 0);
    if (out != null) {
      await t.runAsync(() async {
        final image =
            await (pixels.currentContext!.findRenderObject()
                    as RenderRepaintBoundary)
                .toImage();
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory(out).create(recursive: true);
        await File('$out/wrong-scanner-390.png')
            .writeAsBytes(data!.buffer.asUint8List());
        image.dispose();
      });
    }
    text(example);
    text(example);
    await t.pumpAndSettle();
    expect(returns, 1);
    expect(picked, isNotNull);
    text(example);
    await t.pump();
    expect(returns, 1);
    expect(find.text('Open scanner'), findsOneWidget);
  });

  testWidgets(
    'camera failure projects permission message and ignores a queued frame',
    (t) async {
      late void Function(String) text;
      late void Function(QrCameraProblem) problem;
      await t.pumpWidget(
        MaterialApp(
          home: OtpauthScannerPage(
            cameraBuilder: (onText, onError) {
              text = onText;
              problem = onError;
              return const SizedBox();
            },
          ),
        ),
      );
      problem(QrCameraProblem.permissionDenied);
      text(example);
      await t.pumpAndSettle();
      expect(find.textContaining('Camera permission is off'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      problem(QrCameraProblem.unavailable);
      text(example);
      expect(t.takeException(), isNull);
    },
  );
}
