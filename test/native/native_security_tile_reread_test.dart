import 'dart:convert';
import 'dart:io' show Platform, File;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/google_g.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_bridge.dart';
import 'package:otpanda_client/native/native_passkey.dart';
import 'package:otpanda_client/native/native_session.dart';
import 'package:otpanda_client/session_contract.dart';

class _Ks implements NativeKeystore {
  @override
  Future<Uint8List> ensureKey() async =>
      Uint8List.fromList([4, ...List.filled(64, 1)]);
  @override
  Future<Uint8List> beginNewKey() => ensureKey();
  @override
  Future<void> commitNewKey() async {}
  @override
  Future<void> discardNewKey() async {}
  @override
  Future<bool> hasPendingKey() async => false;
  @override
  Future<Uint8List> signDer(Uint8List m, {bool pending = false}) async =>
      Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
  @override
  Future<void> deleteKey() async {}
}

class _St implements NativeSecureStore {
  String? id = 'DEV';
  @override
  Future<String?> readDeviceId() async => id;
  @override
  Future<void> writeDeviceId(String v) async => id = v;
  @override
  Future<void> clear() async => id = null;
}

class _Br implements BrowserHandoff {
  @override
  Future<Uri?> run(Uri u) async => null;
}

class _G implements GoogleIdTokenSource {
  @override
  bool get available => false;
  @override
  Future<String?> idToken({required String nonce}) async => null;
}

class _Pk implements PasskeyAssertionSource, PasskeyCreationSource {
  @override
  bool get available => true;
  @override
  Future<String?> get(String requestJson) async => null;
  @override
  Future<String?> create(String requestJson) async => null;
}

Future<void> _fonts() async {
  Future<void> load(String family, List<String> paths) async {
    final l = FontLoader(family);
    for (final p in paths) {
      l.addFont(Future.value(ByteData.sublistView(File(p).readAsBytesSync())));
    }
    await l.load();
  }

  await load('Figtree', [
    'assets/fonts/Figtree-400.ttf',
    'assets/fonts/Figtree-500.ttf',
    'assets/fonts/Figtree-600.ttf',
    'assets/fonts/Figtree-700.ttf',
  ]);
  await load('BricolageGrotesque', [
    'assets/fonts/BricolageGrotesque-700.ttf',
    'assets/fonts/BricolageGrotesque-800.ttf',
  ]);
  await load('GoogleSans', ['assets/fonts/GoogleSans.ttf']);
  await load('MaterialIcons', [
    '${Platform.environment['FLUTTER_ROOT'] ?? '/tmp/flutter'}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  ]);
}

void main() {
  late List<(String, String, String?)> calls;
  late bool signedOut;
  Map<String, dynamic>? answers;
  var online = true;
  var dropSecurityOnce = false;

  NativeSessionController ctl() => NativeSessionController(
    NativeAuth(
      post: (p, b) async {
        if (p == '/auth/native/renew') {
          if (!online) return (status: 503, body: null);
          return (
            status: 200,
            body: {'access': 'ACC', 'access_expires_at': 9999999999999},
          );
        }
        if (p == '/auth/native/challenge') {
          return (
            status: 200,
            body: {'device_id': 'DEV', 'nonce': 'n', 'expires_at': 5},
          );
        }
        return (status: 404, body: null);
      },
      keystore: _Ks(),
      browser: _Br(),
      google: _G(),
      store: signedOut ? (_St()..id = null) : _St(),
      apiOrigin: 'https://api.example',
      launchUrl: (c, s) => Uri.parse('https://x/#$c$s'),
    ),
  );

  NativeSessionBridge make(NativeSessionController c, {required bool on}) =>
      NativeSessionBridge(
        c,
        (m, p, {body, query, required bearer}) async {
          calls.add((m, p, body));
          if (dropSecurityOnce && p == '/v1/manage/security/status') {
            // The connection drops while the status read is in flight.
            dropSecurityOnce = false;
            online = false;
            return const SessionResponse(401, '{}');
          }
          if (bearer != 'ACC') return const SessionResponse(401, '{}');
          return SessionResponse(200, jsonEncode(answers?[p] ?? {'x': 1}));
        },
        passkeys: _Pk(),
        creation: _Pk(),
        settingsEnabled: on,
      );

  setUp(() {
    calls = [];
    signedOut = false;
    answers = null;
    online = true;
    dropSecurityOnce = false;
  });

  void fixtures() {
    answers = {
      '/v1/manage/session': {
        'ownerId': 'owner',
        'expiresAt': DateTime.now().millisecondsSinceEpoch + 60000,
      },
      '/v1/manage/account': {
        'email': 'fixture@example.test',
        'passkeys': 1,
        'google': true,
        'recoveryDevices': 0,
      },
      '/v1/manage/security/status': {
        'enabled': true,
        'pending': [],
        'changes': [],
      },
      '/v1/manage/recovery/status': {
        'emailEscape': {'enabled': false, 'delayDays': 7},
        'passkeys': [
          {
            'id': 'fixture-key',
            'createdAt': DateTime(2027, 1, 15, 8).millisecondsSinceEpoch,
            'label': 'Fixture phone',
          },
        ],
        'sessions': [],
        'emailRecoveryRequest': null,
      },
    };
  }

  Future<void> mount(
    WidgetTester t,
    NativeSessionBridge b, {
    bool settle = true,
  }) async {
    if (Platform.isLinux) await _fonts();
    t.view.physicalSize = const Size(390, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: otpandaTheme(),
        home: BrowserAccountPage(
          bridge: b,
          accountOnly: true,
          workspaceEnabled: true,
          navigation: 'settings',
        ),
      ),
    );
    if (!settle) {
      await t.pump(const Duration(seconds: 1));
      return;
    }
    await t.pumpAndSettle();
    await t.runAsync(() async {
      await precacheImage(
        MemoryImage(googleGImage),
        t.element(find.byType(BrowserAccountPage)),
      );
    });
  }

  bool tileResolved(WidgetTester t) =>
      find.byType(SwitchListTile).evaluate().isNotEmpty;

  // Regression for #211: the connection drops while the status read is in
  // flight. The read was dropped without a result, the tile stayed a skeleton,
  // and nothing read again when the session came back until a 30 s tick.
  testWidgets(
    'security tile resolves as soon as the session comes back mid-read',
    (t) async {
      fixtures();
      final c = ctl();
      await c.start();
      final b = make(c, on: true);
      await mount(t, b);
      dropSecurityOnce = true;
      await t.tap(find.text('Account & security'));
      await t.pump(const Duration(seconds: 1));
      expect(c.phase, NativeSessionPhase.offline);
      expect(tileResolved(t), isFalse);

      online = true;
      await c.forceRenew();
      await t.pump(const Duration(seconds: 3));
      await t.pump(const Duration(seconds: 3));
      expect(
        calls.where((r) => r.$2 == '/v1/manage/security/status').length,
        2,
      );
      expect(tileResolved(t), isTrue);
      expect(find.text('Verification settings could not load.'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
      c.dispose();
    },
  );
}
