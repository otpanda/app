import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/native/native_offline_setup_dialog.dart';
import 'package:otpanda_client/offline_totp/seed_sync_coordinator.dart';

void main() {
  setUpAll(() async {
    final font = FontLoader('Figtree')
      ..addFont(
        File('assets/fonts/Figtree-400.ttf')
            .readAsBytes()
            .then(ByteData.sublistView),
      )
      ..addFont(
        File('assets/fonts/Figtree-600.ttf')
            .readAsBytes()
            .then(ByteData.sublistView),
      );
    final title = FontLoader('BricolageGrotesque')
      ..addFont(
        File('assets/fonts/BricolageGrotesque-700.ttf')
            .readAsBytes()
            .then(ByteData.sublistView),
      );
    await font.load();
    await title.load();
  });
  for (final (width, scale) in [(390.0, 1.0), (320.0, 2.0)]) {
    testWidgets(
      'live offline progress and Cancel at width $width, scale $scale',
      (t) async {
        await t.binding.setSurfaceSize(Size(width, 720));
        addTearDown(() => t.binding.setSurfaceSize(null));
        final pixels = GlobalKey();
        final running = Completer<NativeOfflineSetupResult>();
        SeedSyncTransfer? transfer;
        NativeOfflineSetupResult? result;
        await t.pumpWidget(
          RepaintBoundary(
            key: pixels,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: buildOtpandaTheme(Brightness.light),
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(scale)),
                child: child!,
              ),
              home: Scaffold(
                body: Center(
                  child: Builder(
                    builder: (context) => TextButton(
                      onPressed: () async {
                        result = await showNativeOfflineSetupDialog(context, (
                          t,
                        ) {
                          transfer = t;
                          return running.future;
                        });
                      },
                      child: const Text('Offline authenticator codes'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await t.tap(find.text('Offline authenticator codes'));
        await t.pump();
        await t.pump(const Duration(milliseconds: 300));
        expect(find.text('Setting up offline codes'), findsOneWidget);
        expect(
          t
              .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator),
              )
              .value,
          isNull,
        );
        transfer!.onProgress!((
          stage: SeedSyncDownloadStage.downloading,
          received: 7,
          total: 15,
        ));
        await t.pump();
        expect(
          t
              .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator),
              )
              .value,
          closeTo(7 / 15, .001),
        );
        expect(find.text('Downloaded 7 of 15 keys'), findsOneWidget);
        expect(
          t.getBottomLeft(find.text('Downloaded 7 of 15 keys')).dy,
          lessThan(t.getTopLeft(find.byType(LinearProgressIndicator)).dy),
        );
        final directory = Platform.environment['OTP655_DIALOG_SCREENSHOT_DIR'];
        if (directory != null) {
          await t.runAsync(() async {
            final image =
                await (pixels.currentContext!.findRenderObject()!
                        as RenderRepaintBoundary)
                    .toImage(pixelRatio: 2);
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            await File(
              '$directory/offline-setup-${width.toInt()}-${scale.toInt()}x.png',
            ).writeAsBytes(data!.buffer.asUint8List());
            image.dispose();
          });
        }
        await t.tap(find.text('Cancel'));
        await t.pumpAndSettle();
        expect(result, NativeOfflineSetupResult.cancelled);
        expect(transfer!.cancelled, isTrue);
        running.complete(NativeOfflineSetupResult.unconfirmed);
        await t.pump();
        expect(find.text('Setting up offline codes'), findsNothing);
      },
    );
  }

  testWidgets(
    'saving disables Cancel; an uncertain reply never claims success',
    (t) async {
      final running = Completer<NativeOfflineSetupResult>();
      SeedSyncTransfer? transfer;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showNativeOfflineSetupDialog(context, (t) {
                  transfer = t;
                  return running.future;
                }),
                child: const Text('Start'),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('Start'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 300));
      transfer!.onProgress!((
        stage: SeedSyncDownloadStage.saving,
        received: 15,
        total: 15,
      ));
      await t.pump();
      expect(find.text('Saving and checking offline codes…'), findsOneWidget);
      expect(
        t
            .widget<TextButton>(find.widgetWithText(TextButton, 'Cancel'))
            .onPressed,
        isNull,
      );
      running.complete(NativeOfflineSetupResult.unconfirmed);
      await t.pumpAndSettle();
      expect(
        find.textContaining("Couldn't confirm offline setup"),
        findsOneWidget,
      );
      await t.tap(find.text('Close'));
      await t.pumpAndSettle();
      expect(find.text('Setting up offline codes'), findsNothing);
    },
  );
}
