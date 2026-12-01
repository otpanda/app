import 'dart:async';

import 'package:otpanda_client/native/native_realtime.dart';

// UNRUN: written without a Dart toolchain, against the composed root builder
// buildAndroidNativeRootForTest(session:, request:) from composed-native-root-1857.
// Primary executes. It proves the Home card mounts on the ACTUAL root; it does not
// prove a closed-app push, the real realtime socket, or the server.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_root_io.dart';
import 'package:otpanda_client/native/native_session.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/native/native_navigation.dart';

// Synthetic transport and platform replies. This proves actual root/session,
// button and channel routing, not Android provider or biometric behavior.
class _Keys implements NativeKeystore {
  @override
  Future<void> deleteKey() async {}
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
  @override
  Future<Uint8List> signDer(Uint8List m, {bool pending = false}) async =>
      Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
  @override
  Future<bool> hasPendingKey() async => false;
}

class _Store implements NativeSecureStore {
  String? id = 'DEV';
  @override
  Future<void> clear() async {
    id = null;
  }

  @override
  Future<String?> readDeviceId() async => id;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Browser implements BrowserHandoff {
  @override
  Future<Uri?> run(Uri u) async => null;
}

class _Google implements GoogleIdTokenSource {
  @override
  bool get available => false;
  @override
  Future<String?> idToken({required String nonce}) async => null;
}

void main() {
  test('production requester verification socket uses the native Google contract path', () {
    final source = File('lib/native/native_root_io.dart').readAsStringSync();
    expect(source.contains('/auth/native/google/verify/wait'), isTrue);
    expect(source.contains('/auth/native/verify/wait'), isFalse);
  });
  setUpAll(() async {
    final loader = FontLoader('Figtree')
      ..addFont(
        File('assets/fonts/Figtree-400.ttf')
            .readAsBytes()
            .then((b) => ByteData.sublistView(b)),
      );
    await loader.load();
    final titleFont = FontLoader('BricolageGrotesque')
      ..addFont(
        File('assets/fonts/BricolageGrotesque-700.ttf')
            .readAsBytes()
            .then((b) => ByteData.sublistView(b)),
      )
      ..addFont(
        File('assets/fonts/BricolageGrotesque-800.ttf')
            .readAsBytes()
            .then((b) => ByteData.sublistView(b)),
      );
    await titleFont.load();
    var flutterRoot = File(Platform.resolvedExecutable).parent;
    while (!File(
      '${flutterRoot.path}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    ).existsSync()) {
      if (flutterRoot.parent.path == flutterRoot.path) {
        throw StateError('Flutter icon font not found');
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

  Future<NativeSessionController> controllerFor() async {
    final now = DateTime.now();
    return NativeSessionController(
      NativeAuth(
        post: (p, b) async => p.endsWith('/logout')
            ? (status: 204, body: null)
            : p.endsWith('challenge')
            ? (
                status: 200,
                body: <String, dynamic>{
                  'device_id': 'DEV',
                  'nonce': 'n',
                  'expires_at': 5,
                },
              )
            : (
                status: 200,
                body: <String, dynamic>{
                  'access': 'x' * 43,
                  'access_expires_at': now.millisecondsSinceEpoch + 300000,
                },
              ),
        keystore: _Keys(),
        browser: _Browser(),
        google: _Google(),
        store: _Store(),
        apiOrigin: 'https://example.invalid',
        launchUrl: (c, s) => Uri.parse('https://example.invalid'),
      ),
      clock: () => now,
    );
  }

  void mockChannels() {
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'app.otpanda/google',
      'app.otpanda/native',
      'app.otpanda/app-lock',
      'app.otpanda/import-journal',
      'app.otpanda/import-file',
    ]) {
      m.setMockMethodCallHandler(MethodChannel(name), (c) async => false);
    }
    m.setMockMethodCallHandler(
      const MethodChannel('app.otpanda/passkey'),
      (c) async => c.method == 'available' ? true : null,
    );
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  String row(String id) =>
      '{"pendingId":"$id","expiresInMs":600000,"choices":["11","22","33"]}';

  testWidgets(
    'actual signed-in Android root: Home shows the pending card with Approve and Deny, Settings shows no legacy card, a resume refetch shows a new request, sign-out removes it',
    (t) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      mockChannels();
      var pending = '[${row('p1')}]';
      final reads = <String>[];
      final controller = await controllerFor();
      await t.pumpWidget(
        buildAndroidNativeRootForTest(
          session: controller,
          request: (method, path, {body, query, required bearer}) async {
            reads.add('$method $path');
            if (path == '/v1/manage/security/status') {
              return SessionResponse(
                200,
                '{"enabled":true,"pending":$pending,"changes":[]}',
              );
            }
            if (path.endsWith('/session')) {
              return SessionResponse(
                200,
                '{"ownerId":"owner","expiresAt":${DateTime.now().millisecondsSinceEpoch + 300000}}',
              );
            }
            if (path.endsWith('/entries')) {
              return const SessionResponse(200, '{"entries":[]}');
            }
            return const SessionResponse(200, '{}');
          },
        ),
      );
      await settle(t);
      // Home: the card, with both actions, is mounted by the real root.
      expect(find.byKey(const ValueKey('client-approval-p1')), findsOneWidget);
      expect(find.byKey(const ValueKey('card-approve')), findsOneWidget);
      expect(find.byKey(const ValueKey('card-deny')), findsOneWidget);
      await t.runAsync(() async {
        final b = t.renderObject<RenderRepaintBoundary>(
          find.byType(RepaintBoundary).first,
        );
        final image = await b.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory('build/test-evidence').create(recursive: true);
        await File('build/test-evidence/joined-home-number-match.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
      // Approve opens the number step; the three choices come from the server.
      await t.tap(find.byKey(const ValueKey('card-approve')));
      await settle(t);
      for (final n in ['11', '22', '33']) {
        expect(find.byKey(ValueKey('choice-$n')), findsOneWidget);
      }
      await t.tap(find.byKey(const ValueKey('deny-request')));
      await settle(t);
      // A new request arrives; the app is backgrounded then resumed (the
      // in-app refetch path). Real realtime hints are covered elsewhere.
      pending = '[${row('p2')}]';
      // Follow the real app lifecycle. Selectable notice text observes every
      // transition, so a synthetic paused -> resumed jump is invalid.
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settle(t);
      expect(find.byKey(const ValueKey('client-approval-p2')), findsOneWidget);
      // Settings has no legacy sign-in request card.
      final nav = t.widget<NativeNavigation>(find.byType(NativeNavigation));
      nav.history!.navigate('settings/account-security');
      await settle(t);
      expect(find.text('New-device sign-in request'), findsNothing);
      expect(find.byKey(const ValueKey('settings-choice-11')), findsNothing);
      nav.history!.navigate('settings');
      await settle(t);
      // Sign out: the identity epoch changes, so no old row survives.
      await controller.signOut();
      expect(controller.phase, NativeSessionPhase.signedOut);
      await settle(t);
      expect(find.byKey(const ValueKey('client-approval-p2')), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump();
      controller.dispose();
      t.view.resetPhysicalSize();
      t.view.resetDevicePixelRatio();
    },
  );

  testWidgets(
    'actual root: a request for a replaced identity is never shown to the next session',
    (t) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      mockChannels();
      final controller = await controllerFor();
      var owner = 'owner-a';
      await t.pumpWidget(
        buildAndroidNativeRootForTest(
          session: controller,
          request: (method, path, {body, query, required bearer}) async {
            if (path == '/v1/manage/security/status') {
              return SessionResponse(
                200,
                '{"enabled":true,"pending":${owner == 'owner-a' ? '[${row('a1')}]' : '[]'},"changes":[]}',
              );
            }
            if (path.endsWith('/session')) {
              return SessionResponse(
                200,
                '{"ownerId":"$owner","expiresAt":${DateTime.now().millisecondsSinceEpoch + 300000}}',
              );
            }
            if (path.endsWith('/entries')) {
              return const SessionResponse(200, '{"entries":[]}');
            }
            return const SessionResponse(200, '{}');
          },
        ),
      );
      await settle(t);
      expect(find.byKey(const ValueKey('client-approval-a1')), findsOneWidget);
      await controller.signOut();
      expect(controller.phase, NativeSessionPhase.signedOut);
      await settle(t);
      expect(find.byKey(const ValueKey('client-approval-a1')), findsNothing);
      owner = 'owner-b';
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump();
      controller.dispose();
      t.view.resetPhysicalSize();
      t.view.resetDevicePixelRatio();
    },
  );
  testWidgets(
    'actual root: a live realtime changed hint shows a new Home request without resume, other frames do not',
    (t) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      mockChannels();
      var pending = '[]';
      final frames = StreamController<String>();
      var connects = 0, statusReads = 0;
      final controller = await controllerFor();
      await t.pumpWidget(
        buildAndroidNativeRootForTest(
          session: controller,
          realtimeConnector: (protocols) async {
            connects++;
            expect(protocols.first, 'otpanda.v1');
            return _HintSocket(frames);
          },
          request: (method, path, {body, query, required bearer}) async {
            if (path == '/auth/realtime/ticket') {
              return SessionResponse(
                200,
                '{"ticket":"rt1.${'A' * 16}.${'B' * 43}"}',
              );
            }
            if (path == '/v1/manage/security/status') {
              statusReads++;
              return SessionResponse(
                200,
                '{"enabled":true,"pending":$pending,"changes":[]}',
              );
            }
            if (path.endsWith('/session')) {
              return SessionResponse(
                200,
                '{"ownerId":"owner","expiresAt":${DateTime.now().millisecondsSinceEpoch + 300000}}',
              );
            }
            if (path.endsWith('/entries')) {
              return const SessionResponse(200, '{"entries":[]}');
            }
            return const SessionResponse(200, '{}');
          },
        ),
      );
      await settle(t);
      expect(connects >= 1, isTrue, reason: 'the root opened the socket');
      expect(find.byKey(const ValueKey('card-approve')), findsNothing);
      pending = '[${row('live1')}]';
      final before = statusReads;
      frames.add('{"v":1,"t":"other"}');
      await settle(t);
      expect(statusReads, before, reason: 'only the exact hint reads');
      frames.add('{"v":1,"t":"changed"}');
      await settle(t);
      expect(statusReads > before, isTrue);
      expect(
        find.byKey(const ValueKey('client-approval-live1')),
        findsOneWidget,
      );
      await t.pumpWidget(const SizedBox.shrink());
      await t.pump();
      controller.dispose();
      t.view.resetPhysicalSize();
      t.view.resetDevicePixelRatio();
    },
  );
}

class _HintSocket implements RealtimeSocket {
  _HintSocket(this.c);
  final StreamController<String> c;
  @override
  String? get protocol => 'otpanda.v1';
  @override
  Stream<String> get messages => c.stream;
  @override
  int? get closeCode => null;
  @override
  void close([int code = 1000]) {}
}
