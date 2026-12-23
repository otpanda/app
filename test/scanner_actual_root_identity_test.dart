import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/offline_totp/google_migration.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/qr_camera.dart';

import 'browser_import_root_test.dart' show Host;
import 'transfer/batch_import_saver_test.dart' show Journal;

class RootHost extends Host implements TotpManagementBridge {
  RootHost() : super(Journal());
  void Function()? revoked;
  final beginGate = Completer<void>();
  bool holdBegin = false;
  int adds = 0;
  @override
  void onProfileRevoked(void Function() f) => revoked = f;
  @override
  Future<SessionResponse> importPost(String path, String raw, int epoch) async {
    final r = await super.importPost(path, raw, epoch);
    // The commit already happened server-side; only the reply is in flight.
    if (holdBegin && path.endsWith('batch-begin')) {
      await beginGate.future;
    }
    return r;
  }

  @override
  Future<String> addTotp(
    String label,
    String account,
    String secret, {
    String? catalogId,
  }) async {
    adds++;
    return 'entry';
  }

  @override
  Future<SessionResponse> totpCode(String id) async =>
      const SessionResponse(404, '{}');
  @override
  Future<SessionResponse> read(String p) async {
    if (p == '/v1/manage/account') {
      return const SessionResponse(200, '{"passkeys":1}');
    }
    return super.read(p);
  }

  void endIdentity() {
    status = 'idle';
    revoked!();
  }
}

void main() {
  setUpAll(() async {
    final font = FontLoader('Figtree');
    for (final weight in [400, 500, 600, 700]) {
      font.addFont(
        File('assets/fonts/Figtree-$weight.ttf')
            .readAsBytes()
            .then(ByteData.sublistView),
      );
    }
    await font.load();
    final title = FontLoader('BricolageGrotesque');
    for (final weight in [700, 800]) {
      title.addFont(
        File('assets/fonts/BricolageGrotesque-$weight.ttf')
            .readAsBytes()
            .then(ByteData.sublistView),
      );
    }
    await title.load();
    const relative =
        'bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf';
    var root = File(Platform.resolvedExecutable).parent;
    while (!File('${root.path}/$relative').existsSync()) {
      if (root.parent.path == root.path) {
        throw StateError('Flutter icon font not found');
      }
      root = root.parent;
    }
    final icons = FontLoader('MaterialIcons');
    icons.addFont(
      File('${root.path}/$relative').readAsBytes().then(ByteData.sublistView),
    );
    await icons.load();
  });
  for (final inFlight in [false, true]) {
    testWidgets(
      'actual root profile invalidation closes Add-key review; begin in flight $inFlight never double-commits',
      (t) async {
        t.view.physicalSize = const Size(1000, 900);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        final h = RootHost()..holdBegin = inFlight;
        // No physical camera in widget tests. Hold enumeration so the actual
        // camera widget remains mounted and its public QR callback is usable.
        final cameras = Completer<List<Object?>>();
        const channel = MethodChannel('plugins.flutter.io/camera');
        final messenger = t.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          return call.method == 'availableCameras'
              ? await cameras.future
              : null;
        });
        addTearDown(() {
          if (!cameras.isCompleted) cameras.complete(const []);
          messenger.setMockMethodCallHandler(channel, null);
        });
        await t.pumpWidget(
          MaterialApp(
            theme: otpandaTheme(),
            home: BrowserAccountPage(
              bridge: h,
              workspaceEnabled: true,
              navigation: 'codes',
            ),
          ),
        );
        for (var i = 0; i < 10; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        await t.tap(find.text('Add authenticator'));
        for (var i = 0; i < 10; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        final dialog = find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == '_AddTotp',
        );
        expect(dialog, findsOneWidget);
        final camera = find.descendant(
          of: dialog,
          matching: find.byType(QrCameraView),
        );
        expect(camera, findsOneWidget);
        t
            .widget<QrCameraView>(camera)
            .onText(
              encodeMigrationUris([
                OtpAccount(
                  issuer: null,
                  accountName: 'synthetic',
                  secret: Uint8List.fromList(List.filled(20, 42)),
                ),
              ], batchId: 91).single,
            );
        for (var i = 0; i < 10; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(find.text('Review import'), findsOneWidget);
        if (!inFlight) {
          final view = t.binding.renderViews.first;
          await t.runAsync(() async {
            final image = await (view.debugLayer! as OffsetLayer).toImage(
              Offset.zero & view.size,
            );
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            final file = File('build/test-evidence/scanner-root-review.png');
            file.parent.createSync(recursive: true);
            await file.writeAsBytes(data!.buffer.asUint8List());
            image.dispose();
          });
        }
        if (inFlight) {
          await t.tap(find.text('Import 1 account'));
          for (var i = 0; i < 10; i++) {
            await t.pump(const Duration(milliseconds: 100));
          }
          // Protocol 3: the begin request itself commits; no passkey proof.
          expect(h.begin, 1);
          expect(h.proof, 0);
          expect(h.finish, 0);
        }
        h.endIdentity();
        await t.pump(const Duration(seconds: 2));
        for (var i = 0; i < 10; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        expect(find.text('Review import'), findsNothing);
        expect(dialog, findsNothing);
        if (inFlight) {
          h.beginGate.complete();
          for (var i = 0; i < 10; i++) {
            await t.pump(const Duration(milliseconds: 100));
          }
        }
        expect(h.begin, inFlight ? 1 : 0);
        expect(h.finish, 0);
        expect(h.adds, 0);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
        cameras.complete(const []);
        for (var i = 0; i < 10; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
      },
    );
  }
}
