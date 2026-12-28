import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/otp_notice.dart';
import 'package:otpanda_client/otpauth.dart';
import 'package:otpanda_client/qr_camera.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/adaptive_panel.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/totp_enrollment.dart';

class _Bridge implements TotpManagementBridge {
  final adds = <List<String>>[];
  final catalogIds = <String?>[];
  Completer<void>? gate;
  bool failNext = false;
  @override
  Future<String> addTotp(
    String label,
    String account,
    String secret, {
    String? catalogId,
  }) async {
    adds.add([label, account, secret]);
    catalogIds.add(catalogId);
    await gate?.future;
    if (failNext) {
      failNext = false;
      throw StateError('save failed');
    }
    return 'entry';
  }

  @override
  Future<SessionResponse> totpCode(String entryId) async =>
      const SessionResponse(200, '{}');
}

const _uri =
    'otpauth://totp/GitHub:bob%40example.test?secret=JBSWY3DPEHPK3PXP&issuer=GitHub';

// Pixel captures need local fonts and are only taken on request:
// GOLDENS=1 flutter test --update-goldens test/add_authenticator_flow_test.dart
final _captureDirectory = Platform.environment['SCREENSHOT_DIR'];
final _shots = Platform.environment['GOLDENS'] == '1';
Future<void> _shot(String name) async {
  if (!_shots) return;
  await expectLater(
    find.byType(AdaptivePanel),
    matchesGoldenFile('goldens/$name.png'),
  );
}

Future<void> _capture(WidgetTester t, GlobalKey boundary, String name) async {
  if (_captureDirectory == null) return;
  await t.runAsync(() async {
    final render =
        boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final image = await render.toImage();
    final data = await image.toByteData(format: ImageByteFormat.png);
    File('$_captureDirectory/$name.png').writeAsBytesSync(
      data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
    image.dispose();
  });
}

Future<void> _fonts() async {
  if (!_shots && _captureDirectory == null) return;
  Future<void> load(String family, List<String> paths) async {
    final l = FontLoader(family);
    for (final p in paths) {
      l.addFont(Future.value(ByteData.sublistView(File(p).readAsBytesSync())));
    }
    await l.load();
  }

  await load('Figtree', [
    'assets/fonts/Figtree-400.ttf',
    'assets/fonts/Figtree-600.ttf',
    'assets/fonts/Figtree-700.ttf',
  ]);
  await load('BricolageGrotesque', [
    'assets/fonts/BricolageGrotesque-700.ttf',
    'assets/fonts/BricolageGrotesque-800.ttf',
  ]);
  await load('MaterialIcons', [
    '${Platform.environment['FLUTTER_ROOT'] ?? '/tmp/flutter'}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  ]);
}

void main() {
  late void Function(String) scan;
  late void Function(QrCameraProblem) problem;
  late int cameras, disposed;
  late _Bridge bridge;

  Widget fakeCamera(void Function(String) t, void Function(QrCameraProblem) p) {
    scan = t;
    problem = p;
    return _Fake(onInit: () => cameras++, onDispose: () => disposed++);
  }

  Future<void> open(WidgetTester t, {GlobalKey? capture}) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        theme: capture == null
            ? ThemeData(fontFamily: 'Figtree')
            : buildOtpandaTheme(Brightness.light),
        builder: capture == null
            ? null
            : (_, child) => RepaintBoundary(key: capture, child: child!),
        home: Builder(
          builder: (c) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => addTotpDialog(c, bridge, camera: fakeCamera),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
  }

  setUpAll(_fonts);
  setUp(() {
    cameras = 0;
    disposed = 0;
    bridge = _Bridge();
  });

  testWidgets('a phone sign-in code in the add dialog says what it is', (
    t,
  ) async {
    await open(t);
    scan('["otpanda-phone-signin",1,"abcdefghijkl","otpda_${'A' * 55}"]');
    await t.pumpAndSettle();
    expect(find.textContaining('This is a sign-in code'), findsOneWidget);
    expect(find.textContaining('Sign in another device'), findsOneWidget);
    // A sign-in code in this scanner is the user's own QR: a warning, never an error.
    expect(
      t.widget<OtpNotice>(find.byType(OtpNotice)).severity,
      OtpNoticeSeverity.warning,
    );
    expect(find.text('Add'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('scan and manual seven-digit URI save exact non-default period', (
    t,
  ) async {
    for (final manual in [false, true]) {
      bridge = _Bridge();
      await open(t);
      const uri =
          'otpauth://totp/Seven:alice?secret=JBSWY3DPEHPK3PXP&issuer=Seven&digits=7&period=20';
      if (manual) {
        await t.tap(find.text('Enter key manually'));
        await t.pumpAndSettle();
        await t.enterText(find.byType(TextField), uri);
        await t.pump();
        await t.tap(find.text('Next'));
      } else {
        scan(uri);
      }
      await t.pumpAndSettle();
      expect(find.text('Add'), findsOneWidget);
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      expect(bridge.adds.single, ['Seven', 'alice', uri]);
      await t.pumpWidget(const SizedBox());
    }
  });
  testWidgets(
    'opens straight to the camera: no fields, no Next, no extra tap',
    (t) async {
      await open(t);
      expect(find.text('Add authenticator'), findsOneWidget);
      expect(cameras, 1);
      expect(find.byType(TextField), findsNothing);
      expect(find.text('Next'), findsNothing);
      expect(find.text('Add'), findsNothing);
      expect(find.text('Enter key manually'), findsOneWidget);
      await _shot('add_authenticator_camera');
    },
  );

  testWidgets(
    'a bad scan keeps scanning with a message; a valid scan advances by itself',
    (t) async {
      await open(t);
      scan('https://example.test/not-a-key');
      await t.pump();
      expect(
        find.text('That QR code is not an authenticator setup code.'),
        findsOneWidget,
      );
      expect(find.text('Add'), findsNothing);
      scan(_uri);
      await t.pumpAndSettle();
      expect(disposed, 1, reason: 'camera is released when the stage changes');
      expect(find.text('Add'), findsOneWidget);
      expect(find.text('GitHub'), findsOneWidget);
      expect(find.text('bob@example.test'), findsOneWidget);
      expect(find.text('JBSWY3DPEHPK3PXP'), findsNothing);
      scan(_uri);
      await t.pump();
      expect(bridge.adds, isEmpty);
      await _shot('add_authenticator_details');
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      expect(bridge.adds, [
        ['GitHub', 'bob@example.test', _uri],
      ]);
    },
  );

  testWidgets(
    'manual mode replaces the camera, Next waits for a valid key, toggle goes back',
    (t) async {
      await open(t);
      await t.tap(find.text('Enter key manually'));
      await t.pumpAndSettle();
      expect(disposed, 1);
      expect(find.text('Scan QR code'), findsOneWidget);
      bool nextEnabled() =>
          t
              .widget<FilledButton>(find.widgetWithText(FilledButton, 'Next'))
              .onPressed !=
          null;
      expect(nextEnabled(), isFalse);
      await t.enterText(find.byType(TextField), 'NOTAVALIDKEY');
      await t.pump();
      expect(nextEnabled(), isFalse);
      await t.enterText(find.byType(TextField), 'jbsw-y3dp ehpk 3pxp');
      await t.pump();
      expect(nextEnabled(), isTrue);
      await t.pump(const Duration(milliseconds: 500));
      await _shot('add_authenticator_manual');
      await t.tap(find.text('Scan QR code'));
      await t.pumpAndSettle();
      expect(cameras, 2);
      expect(find.byType(TextField), findsNothing);
      await t.tap(find.text('Enter key manually'));
      await t.pumpAndSettle();
      expect(
        t.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      await t.enterText(find.byType(TextField), 'JBSWY3DPEHPK3PXP');
      await t.pump();
      await t.tap(find.text('Next'));
      await t.pumpAndSettle();
      expect(find.text('Add'), findsOneWidget);
      expect(
        t.widget<TextField>(find.byType(TextField).at(0)).controller!.text,
        isEmpty,
      );
      await t.enterText(find.byType(TextField).at(0), 'Mine');
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      expect(bridge.adds.single, ['Mine', '', 'JBSWY3DPEHPK3PXP']);
    },
  );

  testWidgets('a discarded camera cannot advance or alter the manual form', (
    t,
  ) async {
    final capture = GlobalKey();
    await open(t, capture: capture);
    final staleScan = scan, staleProblem = problem;
    await t.tap(find.text('Enter key manually'));
    await t.pumpAndSettle();
    staleScan(_uri);
    staleProblem(QrCameraProblem.permissionDenied);
    await t.pumpAndSettle();
    expect(find.text('Add'), findsNothing);
    expect(find.byKey(const Key('camera-problem')), findsNothing);
    final input = find.byType(TextField);
    expect(t.widget<TextField>(input).obscureText, isTrue);
    await t.tap(find.byTooltip('Show key'));
    await t.pump();
    expect(t.widget<TextField>(input).obscureText, isFalse);
    await t.tap(find.byTooltip('Hide key'));
    await t.pump();
    expect(t.widget<TextField>(input).obscureText, isTrue);
    await _capture(t, capture, 'otp669-add-authenticator-manual');
    await t.tap(find.text('Scan QR code'));
    await t.pumpAndSettle();
    staleScan(_uri);
    await t.pump();
    expect(find.text('Add'), findsNothing);
    scan(_uri);
    await t.pumpAndSettle();
    expect(find.text('Add'), findsOneWidget);
    expect(bridge.adds, isEmpty);
  });

  testWidgets('camera permission or hardware problem points to manual entry', (
    t,
  ) async {
    await open(t);
    problem(QrCameraProblem.permissionDenied);
    await t.pump();
    expect(find.textContaining('Camera permission is off'), findsOneWidget);
    expect(find.text('Enter key manually'), findsOneWidget);
  });

  testWidgets(
    'cannot be dismissed while saving; the finished add returns its id',
    (t) async {
      final gate = bridge.gate = Completer<void>();
      String? result;
      final capture = GlobalKey();
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp(
          theme: buildOtpandaTheme(Brightness.light),
          builder: (_, child) => RepaintBoundary(key: capture, child: child!),
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () async =>
                  result = await addTotpDialog(c, bridge, camera: fakeCamera),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
      scan(_uri);
      await t.pumpAndSettle();
      final save = t
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Add'))
          .onPressed!;
      save();
      save();
      await t.pump();
      await t.pump(const Duration(milliseconds: 240));
      await _capture(t, capture, 'otp669-add-authenticator-saving');
      expect(bridge.adds, hasLength(1));
      // Outside tap (barrier) and back/route pop are both refused while busy.
      await t.tapAt(const Offset(5, 5));
      await t.pump(const Duration(milliseconds: 400));
      expect(find.byType(AdaptivePanel), findsOneWidget);
      await t.state<NavigatorState>(find.byType(Navigator)).maybePop();
      await t.pump(const Duration(milliseconds: 400));
      expect(find.byType(AdaptivePanel), findsOneWidget);
      expect(
        t
            .widget<TextButton>(find.widgetWithText(TextButton, 'Cancel'))
            .onPressed,
        isNull,
      );
      expect(result, isNull);
      gate.complete();
      await t.pumpAndSettle();
      expect(find.byType(AdaptivePanel), findsNothing);
      expect(result, 'entry');
    },
  );

  testWidgets('late enrollment success cannot reopen a retired owner', (
    t,
  ) async {
    final gate = bridge.gate = Completer<void>();
    var active = true, returned = false;
    String? result;
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) => TextButton(
            onPressed: () async {
              result = await addTotpDialog(
                c,
                bridge,
                camera: fakeCamera,
                identityAlive: () => active,
              );
              returned = true;
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    scan(_uri);
    await t.pumpAndSettle();
    await t.tap(find.text('Add'));
    await t.pump();
    expect(bridge.adds, hasLength(1));
    active = false;
    gate.complete();
    await t.pumpAndSettle();
    expect(returned, isTrue);
    expect(result, isNull);
    expect(find.byType(AdaptivePanel), findsNothing);
    expect(find.text('open'), findsOneWidget);
  });

  testWidgets('after a failed save the dialog can be dismissed again', (
    t,
  ) async {
    await open(t);
    scan(_uri);
    await t.pumpAndSettle();
    bridge.failNext = true;
    await t.tap(find.text('Add'));
    await t.pumpAndSettle();
    expect(bridge.adds, hasLength(1));
    expect(find.byType(AdaptivePanel), findsOneWidget);
    await t.tap(find.byKey(const Key('adaptive-panel-close')));
    await t.pumpAndSettle();
    expect(find.byType(AdaptivePanel), findsNothing);
  });

  testWidgets(
    'no camera falls back to manual entry on its own and the camera can be retried',
    (t) async {
      await open(t);
      problem(QrCameraProblem.unavailable);
      await t.pump();
      expect(find.text('Setup key'), findsOneWidget);
      expect(find.byKey(const Key('no-camera-note')), findsOneWidget);
      expect(find.text('Scan QR code'), findsOneWidget);
      expect(find.text('Next'), findsOneWidget);
      await t.tap(find.text('Scan QR code'));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('no-camera-note')), findsNothing);
      expect(find.textContaining('camera is not available'), findsNothing);
      expect(cameras, 2, reason: 'a new camera view was started');
      scan(_uri);
      await t.pumpAndSettle();
      expect(find.text('Add'), findsOneWidget);
    },
  );

  testWidgets('a second failure after the retry falls back again', (t) async {
    await open(t);
    problem(QrCameraProblem.unavailable);
    await t.pump();
    await t.tap(find.text('Scan QR code'));
    await t.pumpAndSettle();
    problem(QrCameraProblem.unavailable);
    await t.pump();
    expect(find.text('Setup key'), findsOneWidget);
  });

  testWidgets(
    'a permission problem keeps its explanation and does not switch',
    (t) async {
      await open(t);
      problem(QrCameraProblem.permissionDenied);
      await t.pump();
      expect(find.text('Setup key'), findsNothing);
      expect(find.textContaining('Camera permission is off'), findsOneWidget);
      await t.tap(find.text('Enter key manually'));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('no-camera-note')), findsNothing);
    },
  );

  test('parseSetupKey accepts display formats and refuses everything else', () {
    expect(parseSetupKey('JBSWY3DPEHPK3PXP')!.uri, 'JBSWY3DPEHPK3PXP');
    expect(parseSetupKey(' jbsw y3dp-ehpk 3pxp== ')!.uri, 'JBSWY3DPEHPK3PXP');
    expect(parseSetupKey(_uri)!.name, 'GitHub');
    expect(parseSetupKey(''), isNull);
    expect(parseSetupKey('JBSWY3DP'), isNull);
    expect(parseSetupKey('otpauth://hotp/x?secret=JBSWY3DPEHPK3PXP'), isNull);
    // A vendor extension is ignored rather than refused: the code it
    // accompanies is still usable, so the account can be added.
    expect(
      parseSetupKey('otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&evil=1')!.name,
      'x',
    );
    // A counter is a different kind of code, so it stays refused.
    expect(
      parseSetupKey('otpauth://totp/x?secret=JBSWY3DPEHPK3PXP&counter=1'),
      isNull,
    );
  });
  testWidgets(
    'camera permission off is a warning notice, kept until the user acts, '
    'and fits a 320px dialog at 2x text',
    (t) async {
      await open(t);
      t.view.physicalSize = const Size(320, 640);
      problem(QrCameraProblem.permissionDenied);
      await t.pump();
      final n = t.widget<OtpNotice>(find.byKey(const Key('camera-problem')));
      expect(n.severity, OtpNoticeSeverity.warning);
      expect(
        n.message,
        'Camera permission is off. Allow camera access in settings, or enter the key manually.',
      );
      expect(n.dismiss, OtpNoticeDismiss.manual);
      expect(
        find.byIcon(OtpNotice.iconFor(OtpNoticeSeverity.warning)),
        findsOneWidget,
      );
      // The camera area has a fixed height: the notice scrolls rather than
      // overflowing at large text.
      await t.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(2),
          ),
          child: MaterialApp(
            home: Builder(
              builder: (c) => Scaffold(
                body: TextButton(
                  onPressed: () => addTotpDialog(c, bridge, camera: fakeCamera),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('open'));
      await t.pumpAndSettle();
      problem(QrCameraProblem.permissionDenied);
      await t.pump();
      expect(find.byKey(const Key('camera-problem')), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('no camera at all is an info notice, not an error', (t) async {
    await open(t);
    problem(QrCameraProblem.unavailable);
    await t.pump();
    final n = t.widget<OtpNotice>(find.byKey(const Key('no-camera-note')));
    expect(n.severity, OtpNoticeSeverity.info);
    expect(n.message, 'No camera found. Enter the key manually.');
    expect(n.dismiss, OtpNoticeDismiss.manual);
  });
}

class _Fake extends StatefulWidget {
  const _Fake({required this.onInit, required this.onDispose});
  final VoidCallback onInit, onDispose;
  @override
  State<_Fake> createState() => _FakeState();
}

class _FakeState extends State<_Fake> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  void dispose() {
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const ColoredBox(
    color: Color(0xFF222B33),
    child: Center(
      child: Text(
        'camera preview (test stand-in)',
        style: TextStyle(color: Colors.white70),
      ),
    ),
  );
}
