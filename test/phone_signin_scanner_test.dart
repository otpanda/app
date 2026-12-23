import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/phone_signin_scanner.dart';

void main() {
  setUpAll(() async {
    final font = FontLoader('Figtree')
      ..addFont(
        File('assets/fonts/Figtree-400.ttf')
            .readAsBytes()
            .then((b) => ByteData.sublistView(b)),
      );
    await font.load();
    var flutterRoot = File(Platform.resolvedExecutable).parent;
    while (!File(
      '${flutterRoot.path}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    ).existsSync()) {
      if (flutterRoot.parent.path == flutterRoot.path) {
        throw StateError('Flutter icon font missing');
      }
      flutterRoot = flutterRoot.parent;
    }
    final icons = FontLoader('MaterialIcons')
      ..addFont(
        File(
          '${flutterRoot.path}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
        ).readAsBytes().then((b) => ByteData.sublistView(b)),
      );
    await icons.load();
  });
  testWidgets(
    'settings scanner binds before presenting exactly3 numbers, no accidental approve',
    (t) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      var scans = 0, decisions = 0;
      String? selected;
      late void Function(String) feed;
      final key = GlobalKey();
      await t.pumpWidget(
        MaterialApp(
          theme: ThemeData(fontFamily: 'Figtree'),
          home: RepaintBoundary(
            key: key,
            child: PhoneSigninScanner(
              cameraBuilder: (onText, onError) {
                feed = onText;
                return const ColoredBox(color: Colors.grey);
              },
              onScan: (q) async {
                scans++;
                return ['123456', '654321', '345678'];
              },
              onDecide: (q, n) async {
                decisions++;
                selected = n;
                return 'approved';
              },
            ),
          ),
        ),
      );
      feed('otpauth://totp/test?secret=ABC');
      await t.pumpAndSettle();
      expect(scans, 0);
      expect(decisions, 0);
      feed(
        jsonEncode([
          'otpanda-phone-signin',
          1,
          'abcdefghijkl',
          'otpda_${'A' * 55}',
        ]),
      );
      await t.pumpAndSettle();
      expect(scans, 1);
      expect(decisions, 0);
      expect(find.text('123456'), findsOneWidget);
      expect(find.text('654321'), findsOneWidget);
      expect(find.text('345678'), findsOneWidget);
      if (Platform.environment['PHONE_PROOF_DIR'] != null) {
        await t.runAsync(() async {
          final image =
              await (key.currentContext!.findRenderObject()
                      as RenderRepaintBoundary)
                  .toImage();
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          File(
            '${Platform.environment['PHONE_PROOF_DIR']}/phone-settings-three-choice.png',
          ).writeAsBytesSync(data!.buffer.asUint8List());
        });
      }
      await t.tap(find.text('654321'));
      await t.pumpAndSettle();
      expect(decisions, 1);
      expect(selected, '654321');
      expect(
        find.text('Sign-in approved. Continue on the other device.'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('signin-result-approved')), findsOneWidget);
      expect(
        t.getSize(find.byKey(const Key('signin-result-approved'))).width,
        greaterThanOrEqualTo(96),
      );
    },
  );
  testWidgets('the same frame cannot start a second decision before readback', (
    t,
  ) async {
    final result = Completer<String>();
    var scans = 0, decisions = 0;
    late void Function(String) feed;
    await t.pumpWidget(
      MaterialApp(
        home: PhoneSigninScanner(
          cameraBuilder: (onText, _) {
            feed = onText;
            return const SizedBox();
          },
          onScan: (_) async {
            scans++;
            return ['123456', '654321', '345678'];
          },
          onDecide: (_, number) {
            decisions++;
            expect(number, '123456');
            return result.future;
          },
        ),
      ),
    );
    final qr = jsonEncode([
      'otpanda-phone-signin',
      1,
      'abcdefghijkl',
      'otpda_${'A' * 55}',
    ]);
    feed(qr);
    feed(qr);
    await t.pumpAndSettle();
    expect(scans, 1);
    final accept = t
        .widget<FilledButton>(
          find.ancestor(
            of: find.text('123456'),
            matching: find.byType(FilledButton),
          ),
        )
        .onPressed!;
    final deny = t
        .widget<OutlinedButton>(
          find.ancestor(
            of: find.text('Deny request'),
            matching: find.byType(OutlinedButton),
          ),
        )
        .onPressed!;
    accept();
    deny();
    expect(decisions, 1);
    await t.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    result.complete('approved');
    await t.pumpAndSettle();
    deny();
    feed(qr);
    expect(scans, 1);
    expect(decisions, 1);
    expect(find.byKey(const Key('signin-result-approved')), findsOneWidget);
  });

  for (final deny in [false, true]) {
    testWidgets(
      deny ? 'explicit deny is distinct' : 'wrong number stays denied',
      (t) async {
        t.view.physicalSize = const Size(390, 844);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        late void Function(String) feed;
        final key = GlobalKey();
        await t.pumpWidget(
          MaterialApp(
            theme: ThemeData(fontFamily: 'Figtree'),
            home: RepaintBoundary(
              key: key,
              child: PhoneSigninScanner(
                cameraBuilder: (onText, onError) {
                  feed = onText;
                  return const SizedBox();
                },
                onScan: (_) async => ['123456', '654321', '345678'],
                onDecide: (_, number) async => 'denied',
              ),
            ),
          ),
        );
        feed(
          jsonEncode([
            'otpanda-phone-signin',
            1,
            'abcdefghijkl',
            'otpda_${'A' * 55}',
          ]),
        );
        await t.pumpAndSettle();
        await t.tap(find.text(deny ? 'Deny request' : '123456'));
        await t.pumpAndSettle();
        expect(
          find.text(
            deny
                ? 'Sign-in denied. The other device was not signed in.'
                : 'The number did not match. Sign-in was denied.',
          ),
          findsOneWidget,
        );
        expect(
          find.text('Sign-in approved. Continue on the other device.'),
          findsNothing,
        );
        if (Platform.environment['PHONE_PROOF_DIR'] != null) {
          await t.runAsync(() async {
            final image =
                await (key.currentContext!.findRenderObject()
                        as RenderRepaintBoundary)
                    .toImage();
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            File(
              '${Platform.environment['PHONE_PROOF_DIR']}/phone-result-${deny ? 'denied' : 'mismatch'}.png',
            ).writeAsBytesSync(data!.buffer.asUint8List());
          });
        }
      },
    );
  }
}
