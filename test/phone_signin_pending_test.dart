import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/phone_signin_pending.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/native/native_phone_approver.dart';
import 'package:otpanda_client/native/native_passkey.dart';

class Pass implements PasskeyAssertionSource {
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class Live implements RealtimeBridge {
  void Function(String)? listener;
  int stops = 0;
  @override
  void Function() realtimeSubscribe(void Function(String) l) {
    listener = l;
    return () {
      listener = null;
      stops++;
    };
  }
}

class Approver extends NativePhoneApprover {
  Approver()
    : super(
        request: (_, path, {body, required bearer, query}) =>
            throw UnimplementedError(),
        bearer: () async => 'a',
        identity: () => 0,
        passkeys: Pass(),
      );
  int calls = 0, presentations = 0, decisions = 0;
  Completer<List<String>>? barrier;
  @override
  Future<List<String>> pending() async {
    calls++;
    return barrier?.future ?? ['abcdefghijkl'];
  }

  @override
  Future<List<String>> presentation(String id) async {
    presentations++;
    return ['123456', '234567', '345678'];
  }
}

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
    'Home pending hint opens bound presentation without scan or approval; background unsubscribes and reconnect catches up',
    (t) async {
      final a = Approver(), r = Live();
      final pixels = GlobalKey();
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(
        MaterialApp(
          theme: ThemeData(fontFamily: 'Figtree'),
          home: Scaffold(
            body: RepaintBoundary(
              key: pixels,
              child: Material(
                color: Colors.white,
                child: PhoneSigninPending(approver: a, realtime: r),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(a.calls, 1);
      if (Platform.environment['PHONE_PROOF_DIR'] != null) {
        await t.runAsync(() async {
          final img =
              await (pixels.currentContext!.findRenderObject()
                      as RenderRepaintBoundary)
                  .toImage();
          final data = await img.toByteData(format: ui.ImageByteFormat.png);
          File(
            '${Platform.environment['PHONE_PROOF_DIR']}/phone-home-pending.png',
          ).writeAsBytesSync(data!.buffer.asUint8List());
        });
      }
      expect(find.text('A device is waiting to sign in'), findsOneWidget);
      await t.tap(find.text('A device is waiting to sign in'));
      await t.pumpAndSettle();
      expect(a.presentations, 1);
      expect(a.decisions, 0);
      expect(find.text('123456'), findsOneWidget);
      await t.pageBack();
      await t.pumpAndSettle();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      expect(r.listener, isNull);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(r.listener, isNotNull);
      expect(a.calls, greaterThan(1));
      await t.pumpWidget(const SizedBox());
      expect(r.listener, isNull);
    },
  );
  testWidgets('hint received while pending read is in flight is not dropped', (
    t,
  ) async {
    final a = Approver()..barrier = Completer<List<String>>(), r = Live();
    await t.pumpWidget(
      MaterialApp(
        theme: ThemeData(fontFamily: 'Figtree'),
        home: Scaffold(
          body: PhoneSigninPending(approver: a, realtime: r),
        ),
      ),
    );
    r.listener!('changed');
    a.barrier!.complete([]);
    a.barrier = null;
    await t.pumpAndSettle();
    expect(a.calls, 2);
    expect(find.text('A device is waiting to sign in'), findsOneWidget);
  });
  testWidgets(
    'replaced pending source ignores old rows and saved tap handlers',
    (t) async {
      final old = Approver(), oldRealtime = Live();
      final next = Approver()..barrier = Completer<List<String>>(),
          nextRealtime = Live();
      Widget app(Approver a, Live r) => MaterialApp(
        home: Scaffold(
          body: PhoneSigninPending(approver: a, realtime: r),
        ),
      );
      await t.pumpWidget(app(old, oldRealtime));
      await t.pumpAndSettle();
      final tap = t.widget<ListTile>(find.byType(ListTile)).onTap!;
      final hint = oldRealtime.listener!;
      old.barrier = Completer<List<String>>();
      hint('changed');
      await t.pumpWidget(app(next, nextRealtime));
      tap();
      hint('changed');
      old.barrier!.complete(['abcdefghijkl']);
      await t.pumpAndSettle();
      expect(old.presentations, 0);
      expect(old.calls, 2);
      expect(next.calls, 1);
      expect(find.byType(ListTile), findsNothing);
      next.barrier!.complete(['bcdefghijklm']);
      await t.pumpAndSettle();
      expect(find.byType(ListTile), findsOneWidget);
    },
  );
}
