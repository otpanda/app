import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, Platform;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/native/desktop_platform.dart';
import 'package:otpanda_client/native/native_navigation.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/transfer/native_export_flow.dart';
import 'package:otpanda_client/transfer/verified_import_flow.dart';
import 'package:otpanda_client/native/native_desktop_root.dart';
import 'package:otpanda_client/native/native_platform_browser.dart';
import 'package:otpanda_client/native/native_root_io.dart';
import 'package:otpanda_client/session_contract.dart';

const _api = 'https://otpanda-api.abrahammurciano.workers.dev';

/// Fake adapters. They are NOT proof of any OS key store, browser handoff or
/// server client kind: they only exercise the shared root against the existing
/// NativeAuth state machine.
class _Keys implements NativeKeystore {
  int begins = 0, commits = 0, discards = 0;
  @override
  Future<Uint8List> ensureKey() async =>
      Uint8List.fromList([4, ...List.filled(64, 1)]);
  @override
  Future<Uint8List> beginNewKey() async {
    begins++;
    return ensureKey();
  }

  @override
  Future<void> commitNewKey() async => commits++;
  @override
  Future<void> discardNewKey() async => discards++;
  @override
  Future<bool> hasPendingKey() async => false;
  @override
  Future<Uint8List> signDer(Uint8List m, {bool pending = false}) async =>
      Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
  @override
  Future<void> deleteKey() async {}
}

class _Store implements NativeSecureStore {
  String? id;
  @override
  Future<String?> readDeviceId() async => id;
  @override
  Future<void> writeDeviceId(String v) async => id = v;
  @override
  Future<void> clear() async => id = null;
}

class _Browser implements BrowserHandoff {
  final urls = <Uri>[];
  @override
  Future<Uri?> run(Uri url) async {
    urls.add(url);
    final state = RegExp(r'state=([A-Za-z0-9_-]{43})')
        .firstMatch(url.fragment)!
        .group(1);
    return Uri.parse('$_api/app-return#code=CODE&state=$state');
  }
}

class _Platform implements DesktopPlatform {
  _Platform(this.os);
  @override
  final DesktopOs os;
  final keys = _Keys();
  @override
  final _Browser browser = _Browser();
  @override
  final _Store store = _Store();
  @override
  bool get authReady => true;
  @override
  NativeKeystore get keystore => keys;
  @override
  RecognitionStore? get recognition => null;
  @override
  Future<String?> deviceLabel() async => 'Test machine';
  final unsup = UnsupportedDesktopPlatform(DesktopOs.linux);
  @override
  get passkeys => unsup.passkeys;
  @override
  get importJournal => unsup.importJournal;
  @override
  Future<String?> pickImportFile() => unsup.pickImportFile();
  @override
  Future<bool> saveExportFile(String n, String t) => unsup.saveExportFile(n, t);
}

Never boom(String what) => throw StateError('unexpected $what');

DesktopTransport _signedInTransport(
  int now, {
  List<(String, Map<String, dynamic>)>? posts,
  List<(String, String, String?)>? calls,
}) => DesktopTransport(
  post: (p, b) async {
    posts?.add((p, b));
    if (p == '/auth/native/exchange') {
      return (
        status: 200,
        body: <String, dynamic>{
          'device_id': 'DEV',
          'access': 'tok',
          'access_expires_at': now + 300000,
        },
      );
    }
    if (p == '/auth/native/logout') {
      return (status: 204, body: null);
    }
    boom('post $p');
  },
  bearer: (m, p, {body, query, required bearer}) async {
    calls?.add((m, p, body));
    expect(bearer, 'tok');
    return SessionResponse(
      200,
      jsonEncode(switch (p) {
        '/v1/manage/session' => {
          'ownerId': 'synthetic',
          'expiresAt': now + 300000,
        },
        '/v1/manage/entries' => {
          'entries': [
            {
              'entry_id': 'e1',
              'service_name': 'Example Mail',
              'capabilities': {'manage': true},
            },
          ],
        },
        '/v1/manage/active-codes' => {
          'records': [
            {
              'entryId': 'e1',
              'code': '112233',
              'receivedAt': now - 1000,
              'expiresAt': now + 29000,
            },
          ],
        },
        '/v1/manage/sources' => {'sources': []},
        '/v1/manage/totp/export-list' => {
          'nextCursor': null,
          'entries': [
            {'entryId': 'e1', 'label': 'Example Mail', 'account': 'a@x.test'},
          ],
        },
        _ => {'records': []},
      }),
    );
  },
  header: (m, p, {body, required bearer, required headers}) async =>
      p == '/v1/manage/totp/export-list'
      ? SessionResponse(
          200,
          jsonEncode({
            'nextCursor': null,
            'entries': [
              {'entryId': 'e1', 'label': 'Example Mail', 'account': 'a@x.test'},
            ],
          }),
        )
      : const SessionResponse(404, '{}'),
);

void main() {
  setUpAll(() async {
    final fonts = [
      ('Figtree', 'assets/fonts/Figtree-400.ttf'),
      ('GoogleSans', 'assets/fonts/GoogleSans.ttf'),
      ('BricolageGrotesque', 'assets/fonts/BricolageGrotesque-700.ttf'),
      ('CodeMono', 'assets/fonts/CodeMono-Regular.ttf'),
    ];
    for (final f in fonts) {
      final l = FontLoader(
        f.$1,
      )..addFont(File(f.$2).readAsBytes().then((b) => ByteData.sublistView(b)));
      await l.load();
    }
    var root = File(Platform.resolvedExecutable).parent;
    while (!File(
      '${root.path}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    ).existsSync()) {
      if (root.parent.path == root.path) return;
      root = root.parent;
    }
    final icons = FontLoader('MaterialIcons')
      ..addFont(
        File(
          '${root.path}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
        ).readAsBytes().then((b) => ByteData.sublistView(b)),
      );
    await icons.load();
  });

  Future<void> shot(WidgetTester t, GlobalKey key, String name) async {
    final dir = Platform.environment['OTPANDA_TEST_SCREENSHOT_DIR'];
    if (dir == null) return;
    await t.runAsync(() async {
      final image =
          await (key.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary)
              .toImage();
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      await File('$dir/$name.png').writeAsBytes(data!.buffer.asUint8List());
      image.dispose();
    });
  }

  void desktopView(WidgetTester t) {
    t.view.physicalSize = const Size(1100, 760);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
  }

  final now = DateTime.now().millisecondsSinceEpoch;

  testWidgets('desktop boot waits for custody and ignores a retired open', (
    t,
  ) async {
    desktopView(t);
    final old = Completer<DesktopPlatform>(),
        next = Completer<DesktopPlatform>();
    final started = <DesktopOs>[];
    final pixels = GlobalKey();
    Future<DesktopPlatform> open(DesktopOs os) {
      started.add(os);
      return os == DesktopOs.linux ? old.future : next.future;
    }

    final transport = DesktopTransport(
      post: (p, b) async => boom('post $p'),
      bearer: (m, p, {body, query, required bearer}) async => boom('bearer $p'),
      header: (m, p, {body, required bearer, required headers}) async =>
          boom('header $p'),
    );
    Widget host(DesktopOs os) => RepaintBoundary(
      key: pixels,
      child: buildDesktopRoot(os: os, openPlatform: open, transport: transport),
    );
    await t.pumpWidget(host(DesktopOs.linux));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await t.pumpWidget(host(DesktopOs.windows));
    old.complete(UnsupportedDesktopPlatform(DesktopOs.linux));
    await t.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byKey(const Key('desktop-unavailable')), findsNothing);
    next.complete(UnsupportedDesktopPlatform(DesktopOs.windows));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('desktop-unavailable')), findsOneWidget);
    expect(started, [DesktopOs.linux, DesktopOs.windows]);
    await shot(t, pixels, 'desktop-boot-unsupported');
  });

  testWidgets(
    'production default: shared sign-in shell, honest unavailable, no network and no Android client kind',
    (t) async {
      desktopView(t);
      final calls = <String>[];
      final pixels = GlobalKey();
      await t.pumpWidget(
        RepaintBoundary(
          key: pixels,
          child: buildDesktopRoot(
            os: DesktopOs.linux,
            platform: UnsupportedDesktopPlatform(DesktopOs.linux),
            transport: DesktopTransport(
              post: (p, b) async {
                calls.add(p);
                boom('post $p');
              },
              bearer: (m, p, {body, query, required bearer}) async {
                calls.add(p);
                boom('bearer $p');
              },
              header: (m, p, {body, required bearer, required headers}) async {
                calls.add(p);
                boom('header $p');
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.byType(NativePlatformBrowserApp), findsNothing);
      expect(find.text('Sign in with a passkey'), findsOneWidget);
      expect(find.text('Create account with a passkey'), findsOneWidget);
      expect(find.byKey(const Key('desktop-unavailable')), findsOneWidget);
      expect(find.text('Open web app'), findsOneWidget);
      await shot(t, pixels, 'desktop-signed-out-unavailable');
      await t.tap(find.text('Sign in with a passkey'));
      await t.pumpAndSettle();
      expect(
        find.textContaining('not available in the OTPanda desktop app yet'),
        findsOneWidget,
      );
      expect(calls, isEmpty, reason: 'nothing reached the auth routes');
      expect(t.takeException(), isNull);
    },
  );

  test(
    'unsupported platform: no key, no id store, no browser, nothing stored',
    () async {
      final p = UnsupportedDesktopPlatform(DesktopOs.windows);
      expect(p.authReady, isFalse);
      expect(await p.store.readDeviceId(), isNull);
      expect(await p.keystore.hasPendingKey(), isFalse);
      for (final f in [
        () => p.keystore.beginNewKey(),
        () => p.keystore.ensureKey(),
        () => p.keystore.commitNewKey(),
        () => p.keystore.signDer(Uint8List(1)),
        () => p.browser.run(Uri.parse('https://x/')),
        () => p.store.writeDeviceId('x'),
      ]) {
        await expectLater(
          f(),
          throwsA(
            isA<NativeAuthException>().having(
              (e) => e.kind,
              'kind',
              'platform_unsupported',
            ),
          ),
        );
      }
    },
  );

  for (final os in DesktopOs.values) {
    testWidgets(
      'fake-adapter chain on ${os.name}: browser handoff, exchange, shared account shell, describe, confirmed ',
      (t) async {
        desktopView(t);
        final platform = _Platform(os);
        final posts = <(String, Map<String, dynamic>)>[];
        final calls = <(String, String, String?)>[];
        final pixels = GlobalKey();
        await t.pumpWidget(
          RepaintBoundary(
            key: pixels,
            child: buildDesktopRoot(
              os: os,
              platform: platform,
              transport: _signedInTransport(now, posts: posts, calls: calls),
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(find.byKey(const Key('desktop-unavailable')), findsNothing);
        expect(find.byType(BrowserAccountPage), findsNothing);
        await t.tap(find.text('Sign in with a passkey'));
        await t.pumpAndSettle();
        // The same PKCE handoff Android uses, through the injected adapters.
        expect(platform.browser.urls, hasLength(1));
        expect(platform.browser.urls.single.fragment, contains('native=1'));
        final ex = posts.firstWhere((p) => p.$1 == '/auth/native/exchange').$2;
        expect(ex['redirect_uri'], '$_api/app-return');
        expect(ex['code'], 'CODE');
        expect(ex['renewal_key'], isA<String>());
        expect(platform.keys.begins, 1);
        expect(platform.keys.commits, 1);
        expect(platform.store.id, 'DEV');
        expect(find.textContaining('Example Mail'), findsWidgets);
        expect(find.textContaining('112 233'), findsWidgets);
        final page = t.widget<BrowserAccountPage>(
          find.byType(BrowserAccountPage),
        );
        expect(page.pendingSignIns, isNotNull);
        expect(page.sharingClient, isNotNull);
        expect(page.transferPageBuilder, isNotNull);
        final binding = page.sharingIdentity as (int, int);
        expect(binding.$2, 0);
        for (
          var i = 0;
          i < 8 && !calls.any((c) => c.$2.endsWith('/describe'));
          i++
        ) {
          await t.pump(const Duration(seconds: 30));
        }
        final describe = calls.firstWhere(
          (c) => c.$2 == '/v1/manage/session/describe',
        );
        final b = jsonDecode(describe.$3!) as Map;
        expect(b['os'], os.describeName);
        expect(b['name'], 'Test machine');
        expect(b['browser'], isNull);
        await shot(t, pixels, 'desktop-signed-in-${os.name}');
        expect(t.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'transfer entry is the shared import flow with an honest missing picker/passkey message, never hidden',
    (t) async {
      desktopView(t);
      final platform = _Platform(DesktopOs.linux);
      final pixels = GlobalKey();
      await t.pumpWidget(
        RepaintBoundary(
          key: pixels,
          child: buildDesktopRoot(
            os: DesktopOs.linux,
            platform: platform,
            transport: _signedInTransport(now),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Sign in with a passkey'));
      await t.pumpAndSettle();
      final nav = t.widget<NativeNavigation>(find.byType(NativeNavigation));
      nav.history!.navigate('settings/transfer-codes');
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(
        find.textContaining('not available on this client yet'),
        findsNothing,
      );
      expect(find.byType(VerifiedImportFlow), findsOneWidget);
      await shot(t, pixels, 'desktop-transfer');
      await t.tap(find.text('Import file'));
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(
        find.textContaining('Opening files is not available'),
        findsOneWidget,
      );
      await shot(t, pixels, 'desktop-transfer-picker-missing');
      await t.tap(find.text('Export'));
      for (var i = 0; i < 15; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(NativeExportFlow), findsOneWidget);
      await shot(t, pixels, 'desktop-export');
      await t.tap(find.text('Continue with 1'));
      for (var i = 0; i < 15; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      await shot(t, pixels, 'desktop-export-continue');
      await t.tap(find.text('Google Authenticator'));
      for (var i = 0; i < 15; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(
        find.textContaining('Passkey confirmation is not available'),
        findsOneWidget,
      );
      await shot(t, pixels, 'desktop-export-passkey');
      expect(t.takeException(), isNull);
    },
  );

  test('describe names are the closed OS families the server accepts', () {
    expect(
      {for (final o in DesktopOs.values) o.describeName},
      {'linux', 'mac', 'windows'},
    );
  });

  testWidgets(
    'buildNativeRoot on this host is the shared shell, not the browser launcher',
    (t) async {
      if (!(Platform.isLinux || Platform.isMacOS || Platform.isWindows)) return;
      desktopView(t);
      await t.pumpWidget(buildNativeRoot());
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await t.pumpAndSettle();
      expect(find.byType(NativePlatformBrowserApp), findsNothing);
      expect(find.text('Sign in with a passkey'), findsOneWidget);
      expect(find.byKey(const Key('desktop-unavailable')), findsOneWidget);
    },
  );
}
