import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/desktop_connect.dart';

class Bridge implements DesktopConnectBridge {
  int sends = 0, cancels = 0;
  Completer<String>? attempt;
  @override
  String get desktopIntent => 'desktop';
  @override
  Future<String> connectDesktop() async {
    sends++;
    return attempt?.future ?? 'retry';
  }

  @override
  void cancelDesktop() {
    cancels++;
  }
}

void main() {
  testWidgets('desktop connection needs explicit confirm and can cancel', (
    t,
  ) async {
    await t.binding.setSurfaceSize(const Size(390, 720));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.runAsync(() async {
      final loader = FontLoader('Roboto')
        ..addFont(
          Future.value(
            ByteData.sublistView(
              File('assets/fonts/Figtree-400.ttf').readAsBytesSync(),
            ),
          ),
        );
      await loader.load();
    });
    final b = Bridge(), key = GlobalKey();
    await t.pumpWidget(
      RepaintBoundary(
        key: key,
        child: MaterialApp(
          theme: ThemeData(fontFamily: 'Roboto'),
          debugShowCheckedModeBanner: false,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showDesktopConnectDialog(context, b),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('Open'));
    await t.pumpAndSettle();
    expect(b.sends, 0);
    expect(find.text('Connect desktop app?'), findsOneWidget);
    final out = Platform.environment['DESKTOP_CONNECT_SHOTS'];
    if (out != null) {
      await t.runAsync(() async {
        final image =
            await (key.currentContext!.findRenderObject()
                    as RenderRepaintBoundary)
                .toImage();
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory(out).create(recursive: true);
        await File('$out/confirm.png').writeAsBytes(data!.buffer.asUint8List());
      });
    }
    b.attempt = Completer<String>();
    final confirm = t
        .widget<FilledButton>(find.byKey(const Key('desktop-connect-confirm')))
        .onPressed!;
    final cancel = t
        .widget<TextButton>(find.byKey(const Key('desktop-connect-cancel')))
        .onPressed!;
    confirm();
    confirm();
    cancel();
    expect(b.sends, 1);
    expect(b.cancels, 0);
    await t.pump();
    expect(
      t
          .widget<FilledButton>(
            find.byKey(const Key('desktop-connect-confirm')),
          )
          .onPressed,
      isNull,
    );
    b.attempt!.complete('retry');
    await t.pumpAndSettle();
    expect(
      find.text('Too many tries. Wait a minute and press Connect again.'),
      findsOneWidget,
    );
    await t.tap(find.byKey(const Key('desktop-connect-cancel')));
    await t.pumpAndSettle();
    expect(b.cancels, 1);
  });
}
