import 'package:otpanda_client/transfer/qr_import_detector.dart';
import 'package:otpanda_client/transfer/universal_scanner.dart';
import 'package:otpanda_client/adaptive_panel.dart';
import 'package:otpanda_client/transfer/import_review.dart';
import 'package:otpanda_client/offline_totp/google_migration.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';

import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:otpanda_client/app_theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/totp_enrollment.dart';

class Bridge implements BrowserSessionBridge, TotpManagementBridge {
  int adds = 0, reads = 0;
  bool fail = false;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
  @override
  Future<String> addTotp(
    String label,
    String account,
    String secret, {
    String? catalogId,
  }) async {
    adds++;
    if (fail) throw const ClientFailure();
    return 'entry';
  }

  @override
  Future<SessionResponse> read(String path) async => SessionResponse(
    200,
    jsonEncode({
      'ownerId': 'owner',
      'expiresAt': DateTime.now().millisecondsSinceEpoch + 60000,
    }),
  );
  @override
  Future<SessionResponse> totpCode(String entryId) async {
    reads++;
    final now = DateTime.now().millisecondsSinceEpoch,
        start = now ~/ 30000 * 30;
    return SessionResponse(
      200,
      jsonEncode({
        'entryId': entryId,
        'code': '123456',
        'period': 30,
        'validFrom': start,
        'validUntil': start + 30,
        'serverNow': now,
      }),
    );
  }
}

class BatchSaver implements ImportSaver {
  int calls = 0;
  @override
  bool get atomic => true;
  @override
  Future<ImportSaveOutcome> save(List<OtpAccount> a) async {
    calls++;
    return ImportSaveOutcome.saved;
  }
}

void main() {
  qrTests();
  testWidgets('camera preview fills the panel width and stays square', (
    t,
  ) async {
    final bridge = Bridge();
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) => TextButton(
            onPressed: () => addTotpDialog(
              c,
              bridge,
              camera: (_, _) => const SizedBox.expand(key: Key('cam')),
            ),
            child: const Text('Add'),
          ),
        ),
      ),
    );
    await t.tap(find.text('Add'));
    await t.pumpAndSettle();
    final size = t.getSize(find.byKey(const Key('cam')));
    expect(size.width, size.height);
    expect(size.height, greaterThan(260));
    await t.pumpWidget(const SizedBox());
  });
  testWidgets(
    'existing add scanner auto-dispatches Google export to whole batch review',
    (t) async {
      final bridge = Bridge(), saver = BatchSaver();
      void Function(String)? scan;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () => addTotpDialog(
                c,
                bridge,
                importSaver: saver,
                camera: (onText, onError) {
                  scan = onText;
                  return const SizedBox();
                },
              ),
              child: const Text('Add'),
            ),
          ),
        ),
      );
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      final a = OtpAccount(
        issuer: null,
        accountName: 'synthetic',
        secret: Uint8List.fromList(List.filled(20, 42)),
      );
      scan!(encodeMigrationUris([a], batchId: 77).single);
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsOneWidget);
      expect(saver.calls, 0);
      expect(bridge.adds, 0);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(saver.calls, 0);
      expect(bridge.adds, 0);
    },
  );

  testWidgets(
    'open dialog: saver missing at first scan shows a transient message, the next frame proceeds once the saver arrives',
    (t) async {
      final bridge = Bridge(), saver = BatchSaver();
      ImportSaver? current;
      void Function(String)? scan;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () => addTotpDialog(
                c,
                bridge,
                importSaverNow: () => current,
                camera: (onText, onError) {
                  scan = onText;
                  return const SizedBox();
                },
              ),
              child: const Text('Add'),
            ),
          ),
        ),
      );
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      final a = OtpAccount(
        issuer: null,
        accountName: 'synthetic',
        secret: Uint8List.fromList(List.filled(20, 42)),
      );
      final uri = encodeMigrationUris([a], batchId: 77).single;
      scan!(uri);
      await t.pumpAndSettle();
      expect(find.textContaining('not ready yet'), findsOneWidget);
      expect(find.text('Review import'), findsNothing);
      current = saver;
      scan!(uri);
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsOneWidget);
      expect(saver.calls, 0);
    },
  );

  Future<void Function(String)> openDialog(
    WidgetTester t,
    Bridge bridge, {
    ImportSaver? captured,
    ImportSaver? Function()? now,
    bool Function()? alive,
  }) async {
    void Function(String)? scan;
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) => TextButton(
            onPressed: () => addTotpDialog(
              c,
              bridge,
              importSaver: captured,
              importSaverNow: now,
              identityAlive: alive,
              camera: (onText, onError) {
                scan = onText;
                return const SizedBox();
              },
            ),
            child: const Text('Add'),
          ),
        ),
      ),
    );
    await t.tap(find.text('Add'));
    await t.pumpAndSettle();
    return scan!;
  }

  String uri() => encodeMigrationUris([
    OtpAccount(
      issuer: null,
      accountName: 'synthetic',
      secret: Uint8List.fromList(List.filled(20, 42)),
    ),
  ], batchId: 77).single;

  testWidgets(
    'live lookup returning null never falls back to a captured saver',
    (t) async {
      final bridge = Bridge(), old = BatchSaver();
      final scan = await openDialog(t, bridge, captured: old, now: () => null);
      scan(uri());
      await t.pumpAndSettle();
      expect(find.textContaining('not ready yet'), findsOneWidget);
      expect(find.text('Review import'), findsNothing);
      expect(old.calls, 0);
    },
  );

  testWidgets(
    'sign-out while open (saver seen, then null) closes the dialog and saves nothing',
    (t) async {
      final bridge = Bridge(), a = BatchSaver();
      ImportSaver? live = a;
      final scan = await openDialog(t, bridge, now: () => live);
      scan(uri());
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsOneWidget);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      live = null;
      expect(find.byType(AdaptivePanel), findsOneWidget);
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.byType(AdaptivePanel), findsNothing);
      expect(a.calls, 0);
      expect(bridge.adds, 0);
    },
  );

  testWidgets(
    'identity switch A to B while open closes the dialog by itself, B is never used, nothing saved',
    (t) async {
      final bridge = Bridge(), a = BatchSaver(), b = BatchSaver();
      ImportSaver? live = a;
      final scan = await openDialog(t, bridge, now: () => live);
      scan(
        'otpauth-migration://offline?data=x',
      ); // malformed: collected nothing, pins A
      await t.pump();
      expect(find.byType(AdaptivePanel), findsOneWidget);
      live = b;
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.byType(AdaptivePanel), findsNothing);
      expect(a.calls + b.calls, 0);
      expect(bridge.adds, 0);
    },
  );

  testWidgets(
    'identity switch between two scans: no review opens with the new owner',
    (t) async {
      final bridge = Bridge(), a = BatchSaver(), b = BatchSaver();
      ImportSaver? live = a;
      final scan = await openDialog(t, bridge, now: () => live);
      scan(uri());
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsOneWidget);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      live = b;
      scan(uri());
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsNothing);
      expect(a.calls + b.calls, 0);
    },
  );

  testWidgets(
    'a throwing detector shows a visible safe message in the Add dialog',
    (t) async {
      final bridge = Bridge();
      importQrDetectors.insert(
        0,
        (s) => s == 'boom' ? throw StateError('x') : null,
      );
      addTearDown(() => importQrDetectors.removeAt(0));
      final scan = await openDialog(t, bridge, captured: BatchSaver());
      scan('boom');
      await t.pumpAndSettle();
      expect(
        find.text('That QR code could not be processed. Try again.'),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('a scanned but unreadable Google export says it was scanned', (
    t,
  ) async {
    late void Function(String) feed;
    await t.pumpWidget(
      MaterialApp(
        home: UniversalScannerPage(
          camera: (onText, onError) {
            feed = onText;
            return const SizedBox();
          },
        ),
      ),
    );
    feed('otpauth-migration://offline?data=AAAA');
    await t.pumpAndSettle();
    expect(find.textContaining('The QR code was scanned'), findsOneWidget);
  });

  testWidgets(
    'a sign-in code and an unknown QR are named in the Import scanner',
    (t) async {
      late void Function(String) feed;
      await t.pumpWidget(
        MaterialApp(
          home: UniversalScannerPage(
            camera: (onText, onError) {
              feed = onText;
              return const SizedBox();
            },
          ),
        ),
      );
      feed('["otpanda-phone-signin",1,"abcdefghijkl","otpda_${'A' * 55}"]');
      await t.pumpAndSettle();
      expect(find.textContaining('This is a sign-in code'), findsOneWidget);
      expect(find.textContaining('Sign in another device'), findsOneWidget);
      feed('hello');
      await t.pumpAndSettle();
      expect(
        find.text('That QR code is not an authenticator setup or export code.'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'a throwing detector shows a visible safe message in the Import scanner',
    (t) async {
      importQrDetectors.insert(
        0,
        (s) => s == 'boom' ? throw StateError('x') : null,
      );
      addTearDown(() => importQrDetectors.removeAt(0));
      late void Function(String) feed;
      await t.pumpWidget(
        MaterialApp(
          home: UniversalScannerPage(
            camera: (onText, onError) {
              feed = onText;
              return const SizedBox();
            },
          ),
        ),
      );
      feed('boom');
      await t.pumpAndSettle();
      expect(
        find.text('That QR code could not be processed. Try again.'),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'ACTIVE review: saver becomes null (sign-out) closes the visible review and the dialog, nothing saved',
    (t) async {
      final bridge = Bridge(), a = BatchSaver();
      ImportSaver? live = a;
      final scan = await openDialog(t, bridge, now: () => live);
      scan(uri());
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsOneWidget);
      live = null;
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsNothing);
      expect(find.byType(AdaptivePanel), findsNothing);
      expect(a.calls, 0);
      expect(bridge.adds, 0);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'ACTIVE review: owner switch A to B closes review and dialog, neither saver is called',
    (t) async {
      final bridge = Bridge(), a = BatchSaver(), b = BatchSaver();
      ImportSaver? live = a;
      final scan = await openDialog(t, bridge, now: () => live);
      scan(uri());
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsOneWidget);
      live = b;
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.text('Review import'), findsNothing);
      expect(find.byType(AdaptivePanel), findsNothing);
      expect(a.calls + b.calls, 0);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'ENTRY form: identity gone clears the entered key and closes the dialog, nothing added',
    (t) async {
      final bridge = Bridge();
      var alive = true;
      final scan = await openDialog(
        t,
        bridge,
        now: () => null,
        alive: () => alive,
      );
      scan(
        'otpauth://totp/Example:a?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Example',
      );
      await t.pumpAndSettle();
      expect(find.byType(TextField), findsWidgets);
      expect(find.byType(AdaptivePanel), findsOneWidget);
      alive = false;
      await t.pump(const Duration(seconds: 2));
      await t.pumpAndSettle();
      expect(find.byType(AdaptivePanel), findsNothing);
      expect(bridge.adds, 0);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'scanner saves batch and returns refresh signal without single enrollment',
    (t) async {
      final bridge = Bridge(), saver = BatchSaver();
      void Function(String)? scan;
      String? result;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () async {
                result = await addTotpDialog(
                  c,
                  bridge,
                  importSaver: saver,
                  camera: (onText, onError) {
                    scan = onText;
                    return const SizedBox();
                  },
                );
              },
              child: const Text('Add'),
            ),
          ),
        ),
      );
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      scan!(
        encodeMigrationUris([
          OtpAccount(
            issuer: null,
            accountName: 'synthetic',
            secret: Uint8List.fromList(List.filled(20, 42)),
          ),
        ], batchId: 78).single,
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Import 1 account'));
      await t.pumpAndSettle();
      // A clean save goes back by itself; there is no saved page or Done.
      expect(find.text('Done'), findsNothing);
      expect(saver.calls, 1);
      expect(bridge.adds, 0);
      expect(result, '');
    },
  );

  testWidgets(
    'scanner marks owned issuer/account matches as possible duplicates',
    (t) async {
      final bridge = Bridge(), saver = BatchSaver();
      void Function(String)? scan;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () => addTotpDialog(
                c,
                bridge,
                importSaver: saver,
                existingImports: {(null, 'synthetic')},
                camera: (onText, onError) {
                  scan = onText;
                  return const SizedBox();
                },
              ),
              child: const Text('Add'),
            ),
          ),
        ),
      );
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      scan!(
        encodeMigrationUris([
          OtpAccount(
            issuer: null,
            accountName: 'synthetic',
            secret: Uint8List.fromList(List.filled(20, 42)),
          ),
        ], batchId: 79).single,
      );
      await t.pumpAndSettle();
      expect(find.textContaining('possible duplicate'), findsWidgets);
      expect(find.text('Import 0 accounts'), findsOneWidget);
      expect(saver.calls, 0);
    },
  );
  testWidgets(
    'enrollment validates, hides secret and requires explicit verification',
    (t) async {
      final bridge = Bridge();
      String? result;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () async {
                result = await addTotpDialog(
                  c,
                  bridge,
                  camera: (_, _) => const SizedBox.expand(),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await t.tap(find.text('Open'));
      await t.pumpAndSettle();
      await t.tap(find.text('Enter key manually'));
      await t.pumpAndSettle();
      expect(t.widget<TextField>(find.byType(TextField)).obscureText, isTrue);
      await t.enterText(find.byType(TextField), 'SYNTHETICKEY');
      await t.pump();
      expect(
        t
            .widget<FilledButton>(find.widgetWithText(FilledButton, 'Next'))
            .onPressed,
        isNull,
      );
      await t.enterText(find.byType(TextField), 'jbsw y3dp ehpk 3pxp');
      await t.pump();
      await t.tap(find.text('Next'));
      await t.pumpAndSettle();
      await t.tap(find.text('Add'));
      await t.pump();
      expect(bridge.adds, 0);
      expect(find.text('Enter a name.'), findsOneWidget);
      await t.enterText(find.byType(TextField).at(0), 'Example');
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      expect(bridge.adds, 1);
      expect(result, 'entry');
    },
  );
  testWidgets('generated code loads automatically and clears on background', (
    t,
  ) async {
    final bridge = Bridge();
    await t.pumpWidget(
      MaterialApp(
        home: TotpEntryDialog(bridge: bridge, entryId: 'entry'),
      ),
    );
    await t.pump();
    await t.pump();
    expect(bridge.reads, 1);
    expect(find.text('123456'), findsOneWidget);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await t.pump();
    expect(find.text('123456'), findsNothing);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump();
    await t.pump();
    expect(bridge.reads, 2);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('an old read cannot return a code after background or retirement', (
    t,
  ) async {
    final bridge = _DeferredCodeBridge();
    final capture = GlobalKey();
    final dir = Platform.environment['SCREENSHOT_DIR'];
    if (dir != null) {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(390, 720);
      addTearDown(t.view.reset);
      await t.runAsync(() async {
        for (final (family, weights) in [
          ('Figtree', ['400', '500', '600', '700']),
          ('BricolageGrotesque', ['700', '800']),
        ]) {
          final font = FontLoader(family);
          for (final weight in weights) {
            font.addFont(
              Future.value(
                ByteData.sublistView(
                  File('assets/fonts/$family-$weight.ttf').readAsBytesSync(),
                ),
              ),
            );
          }
          await font.load();
        }
        final root = Platform.environment['FLUTTER_ROOT'];
        final icons = File(
          '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
        );
        if (icons.existsSync()) {
          await (FontLoader('MaterialIcons')..addFont(
                Future.value(ByteData.sublistView(icons.readAsBytesSync())),
              ))
              .load();
        }
      });
    }
    var active = true;
    void Function()? retire;
    await t.pumpWidget(
      MaterialApp(
        theme: buildOtpandaTheme(Brightness.light),
        home: RepaintBoundary(
          key: capture,
          child: ColoredBox(
            color: const Color(0xFFDFE5E0),
            child: TotpEntryDialog(
              bridge: bridge,
              entryId: 'entry',
              identityAlive: () => active,
              observeRetirement: (callback) {
                retire = callback;
                return () => retire = null;
              },
            ),
          ),
        ),
      ),
    );
    await t.pump();
    expect(bridge.pending, hasLength(1));
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await t.pump();
    bridge.answer(0, '112 233');
    await t.pump();
    await t.pump();
    expect(find.text('112 233'), findsNothing);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump();
    expect(bridge.pending, hasLength(2));
    bridge.answer(1, '654 321');
    await t.pump();
    await t.pump();
    expect(find.text('654 321'), findsOneWidget);
    if (dir != null) {
      await t.runAsync(() async {
        final render =
            capture.currentContext!.findRenderObject() as RenderRepaintBoundary;
        final image = await render.toImage();
        final bytes = await image.toByteData(format: ImageByteFormat.png);
        File('$dir/otp669-generated-dialog.png').writeAsBytesSync(
          bytes!.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
        );
        image.dispose();
      });
    }
    final copy = t
        .widget<IconButton>(
          find.byWidgetPredicate(
            (w) => w is IconButton && w.tooltip == 'Copy code',
          ),
        )
        .onPressed!;
    var writes = 0;
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') writes++;
      return null;
    });
    try {
      active = false;
      retire!();
      // Even a rendered button closure from before the frame checks live scope.
      copy();
      await t.pump();
      expect(writes, 0);
      expect(find.text('654 321'), findsNothing);
      await t.pump(const Duration(seconds: 6));
      expect(bridge.pending, hasLength(2));
      await t.pumpWidget(const SizedBox());
      expect(retire, isNull);
    } finally {
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    }
  });

  testWidgets('a replacement bridge clears the former dialog while loading', (
    t,
  ) async {
    final old = _DeferredCodeBridge(), next = _DeferredCodeBridge();
    Widget app(Bridge bridge) => MaterialApp(
      home: TotpEntryDialog(bridge: bridge, entryId: 'entry'),
    );
    await t.pumpWidget(app(old));
    await t.pump();
    old.answer(0, '112 233');
    await t.pump();
    await t.pump();
    expect(find.text('112 233'), findsOneWidget);
    await t.pumpWidget(app(next));
    await t.pump();
    expect(find.text('112 233'), findsNothing);
    expect(next.pending, hasLength(1));
    next.answer(0, '654 321');
    await t.pump();
    await t.pump();
    expect(find.text('654 321'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}

class _DeferredCodeBridge extends Bridge {
  final pending = <(String, Completer<SessionResponse>)>[];
  @override
  Future<SessionResponse> totpCode(String entryId) {
    final result = Completer<SessionResponse>();
    pending.add((entryId, result));
    return result.future;
  }

  void answer(int index, String code) {
    final (entryId, response) = pending[index];
    final now = DateTime.now().millisecondsSinceEpoch;
    final start = now ~/ 60000 * 60;
    response.complete(
      SessionResponse(
        200,
        jsonEncode({
          'entryId': entryId,
          'code': code,
          'period': 60,
          'validFrom': start,
          'validUntil': start + 60,
          'serverNow': now,
        }),
      ),
    );
  }
}

class MissingPasskeyBridge extends Bridge {
  @override
  Future<SessionResponse> read(String path) async =>
      const SessionResponse(200, '{"passkeys":0}');
}

void qrTests() {}
