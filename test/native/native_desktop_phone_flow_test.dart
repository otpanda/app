import 'dart:async';
import 'dart:io' show File, Platform;
import 'dart:ui' as ui;
import 'dart:convert';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/native/desktop/desktop_custody.dart';
import 'package:otpanda_client/native/desktop/desktop_files.dart';
import 'package:otpanda_client/native/desktop/desktop_platform_impl.dart';
import 'package:otpanda_client/native/desktop/software_key_backend.dart';
import 'package:otpanda_client/native/desktop_platform.dart';
import 'package:otpanda_client/native/native_desktop_root.dart';
import 'package:otpanda_client/native/native_navigation.dart';
import 'package:otpanda_client/native/native_realtime.dart' show RealtimeSocket;
import 'package:otpanda_client/session_contract.dart';

/// SYNTHETIC pieces: in-memory secret vault and state cell (no OS keyring, no
/// files), a fake API and a fake bearer transport. The key is a REAL P-256 key
/// (software backend over the memory vault) and every signature the client
/// makes is verified below with real ECDSA against the public key the client
/// itself sent, using the server's message layouts. Nothing here proves an OS
/// key store, the real server, a WebSocket, or a real device.
class MemVault implements DesktopSecretVault {
  final m = <String, Uint8List>{};
  @override
  Future<Uint8List?> read(String n) async => m[n];
  @override
  Future<void> write(String n, Uint8List v) async =>
      m[n] = Uint8List.fromList(v);
  @override
  Future<void> delete(String n) async => m.remove(n);
}

class MemCell implements DesktopStateCell {
  String? v;
  @override
  Future<bool> sync() async => true;
  @override
  Future<R> transact<R>(
    FutureOr<({String? next, R result})> Function(String?) f,
  ) async {
    final r = await f(v);
    if (r.next != null) v = r.next;
    return r.result;
  }
}

Uint8List _b64(String s) =>
    Uint8List.fromList(base64Url.decode(base64Url.normalize(s)));

class FakeApi {
  FakeApi(this.now);
  final int now;
  final posts = <String>[];
  Uint8List? requestPub, adoptedPub;
  String status = 'approved';
  int answers = 0, tickets = 0;
  final device = 'Dsk0Abc12345';
  final access = 'otpda_${'A' * 55}';
  int logoutStatus = 204;
  int signaturesChecked = 0;
  int phoneSigs = 0, desktopSigs = 0;
  String? claimKind;
  Object? claimPlatform;
  bool badSignature = false;
  int n = 0;

  bool _ok(Uint8List pub, Uint8List msg, String sig) {
    final good = verifyDer(pub, msg, derFromRaw(_b64(sig)));
    if (!good) badSignature = true;
    signaturesChecked++;
    return good;
  }

  Future<({int status, Map<String, dynamic>? body})> post(
    String p,
    Map<String, dynamic> b,
  ) async {
    posts.add(p);
    const fail = (status: 401, body: <String, dynamic>{'error': 'no'});
    if (p == '/auth/phone-signin/time') return (status: 200, body: {'serverNow': now});
    if (p == '/auth/phone-signin/begin') {
      final k = b['request_key_jwk'] as Map;
      requestPub = Uint8List.fromList([
        4,
        ..._b64(k['x'] as String),
        ..._b64(k['y'] as String),
      ]);
      return (
        status: 200,
        body: {
          'requestId': 'Req0Abc12345',
          'rendezvous': 'otpda_${'B' * 55}',
          'expiresAt': now + 300000,
        },
      );
    }
    if (p == '/auth/phone-signin/time') {
      return (status: 200, body: {'serverNow': now});
    }
    if (p.startsWith('/auth/phone-signin/')) {
      final last = p.split('/').last;
      final purpose = last == 'wait-ticket' ? 'ticket' : last;
      final msg = Uint8List.fromList(
        utf8.encode(
          jsonEncode([
            'otpanda-phone-signin-v1',
            purpose,
            b['request_id'],
            b['at'],
          ]),
        ),
      );
      if (!_ok(requestPub!, msg, b['signature'] as String)) return fail;
      phoneSigs++;
      if (purpose == 'answer') {
        answers++;
        return (
          status: 200,
          body: {'number': '482913', 'expiresAt': now + 300000},
        );
      }
      if (purpose == 'ticket') {
        tickets++;
        return (
          status: 200,
          body: {
            'ticket': 'ps1.${'C' * 16}.${'D' * 43}',
            'expiresAt': DateTime.now().millisecondsSinceEpoch + 60000,
          },
        );
      }
      if (purpose == 'status') {
        return (
          status: 200,
          body: {'status': status, 'expiresAt': now + 300000},
        );
      }
      if (purpose == 'claim') {
        claimKind = b['kind'] as String?;
        claimPlatform = b['platform'];
        adoptedPub = requestPub;
        return (
          status: 200,
          body: {
            'outcome': 'claimed',
            'kind': b['kind'],
            'deviceId': device,
            'access': access,
            'accessExpiresAt': DateTime.now().millisecondsSinceEpoch + 300000,
          },
        );
      }
      return fail;
    }
    if (p == '/auth/desktop/challenge') {
      return (
        status: 200,
        body: {
          'device_id': b['device_id'],
          'nonce': 'nonce-${++n}',
          'expires_at': 1900000000000 + n,
        },
      );
    }
    if (p == '/auth/desktop/renew' || p == '/auth/desktop/logout') {
      final renew = p.endsWith('renew');
      // Literal layout from the API (otpanda-desktop-v1, five LF lines),
      // deliberately not built with the client's own helper.
      final msg = Uint8List.fromList(
        utf8.encode(
          [
            'otpanda-desktop-v1',
            'POST /auth/desktop/${renew ? 'renew' : 'logout'}',
            b['device_id'],
            b['nonce'],
            '${b['expires_at']}',
          ].join(String.fromCharCode(10)),
        ),
      );
      if (adoptedPub == null ||
          b['device_id'] != device ||
          !_ok(adoptedPub!, msg, b['signature'] as String)) {
        return fail;
      }
      desktopSigs++;
      if (!renew) return (status: logoutStatus, body: null);
      return (
        status: 200,
        body: {
          'access': access,
          'access_expires_at': DateTime.now().millisecondsSinceEpoch + 300000,
        },
      );
    }
    throw StateError('unexpected post $p');
  }
}

DesktopTransport _transport(FakeApi api) => DesktopTransport(
  post: api.post,
  bearer: (m, p, {body, query, required bearer}) async {
    expect(bearer, api.access);
    return SessionResponse(
      200,
      jsonEncode(switch (p) {
        '/v1/manage/session' => {
          'ownerId': 'synthetic',
          'expiresAt': api.now + 300000,
        },
        '/v1/manage/entries' => {'entries': []},
        '/v1/manage/sources' => {'sources': []},
        _ => {'records': []},
      }),
    );
  },
  header: (m, p, {body, required bearer, required headers}) async =>
      const SessionResponse(404, '{}'),
);

class FakeSocket implements RealtimeSocket {
  final controller = StreamController<String>();
  bool closed = false;
  @override
  String? get protocol => 'otpanda.v1';
  @override
  Stream<String> get messages => controller.stream;
  @override
  int? get closeCode => null;
  @override
  void close([int code = 1000]) {
    closed = true;
    if (!controller.isClosed) unawaited(controller.close());
  }
}

final pixels = GlobalKey();

Future<void> loadFonts() async {
  for (final f in [
    ('Figtree', 'assets/fonts/Figtree-400.ttf'),
    ('GoogleSans', 'assets/fonts/GoogleSans.ttf'),
    ('BricolageGrotesque', 'assets/fonts/BricolageGrotesque-700.ttf'),
    ('CodeMono', 'assets/fonts/CodeMono-Regular.ttf'),
  ]) {
    final l = FontLoader(f.$1)
      ..addFont(File(f.$2).readAsBytes().then((b) => ByteData.sublistView(b)));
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
}

/// Writes a PNG only when OTPANDA_TEST_SCREENSHOT_DIR is set.
Future<void> shot(WidgetTester t, String name) async {
  final dir = Platform.environment['OTPANDA_TEST_SCREENSHOT_DIR'];
  if (dir == null) return;
  await t.runAsync(() async {
    final image =
        await (pixels.currentContext!.findRenderObject()!
                as RenderRepaintBoundary)
            .toImage();
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    await File('$dir/$name.png').writeAsBytes(data!.buffer.asUint8List());
    image.dispose();
  });
}

void main() {
  setUpAll(loadFonts);
  testWidgets(
    'pending request: QR only (instant sign-in, no number step), fake socket hint, approved, claim and adopt',
    (t) async {
      t.view.physicalSize = const Size(1100, 1500);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final api = FakeApi(DateTime.now().millisecondsSinceEpoch)
        ..status = 'pending';
      final vault = MemVault();
      final custody = DesktopCustody(
        backend: SecretVaultKeyBackend(vault, 'memory (synthetic)'),
        vault: vault,
        state: MemCell(),
      );
      final platform = CustodyDesktopPlatform(
        DesktopOs.linux,
        custody,
        FileImportJournal(MemCell()),
      );
      final socket = FakeSocket();
      final protocols = <List<String>>[];
      var accountRealtime = 0;
      final base = _transport(api);
      await t.pumpWidget(
        RepaintBoundary(
          key: pixels,
          child: buildDesktopRoot(
            os: DesktopOs.linux,
            platform: platform,
            transport: DesktopTransport(
              post: base.post,
              bearer: base.bearer,
              header: base.header,
              realtime: (p) async {
                accountRealtime++;
                throw StateError('account realtime must not be used');
              },
              phoneRealtime: (p) async {
                protocols.add(p);
                return socket;
              },
            ),
          ),
        ),
      );
      Future<void> settle() async {
        for (var i = 0; i < 20; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
      }

      await settle();
      await t.tap(find.text('Sign in with your phone'));
      await settle();
      // Pending: QR only. Instant sign-in has no number and no signed
      // 'answer' call. A ticket, one socket.
      expect(find.text('482913'), findsNothing);
      expect(find.textContaining('scan this code'), findsOneWidget);
      await shot(t, 'desktop-phone-pending-qr');
      expect(api.answers, 0, reason: 'no number/answer step');
      expect(api.tickets, 1);
      expect(protocols.single.first, 'otpanda.v1');
      expect(protocols.single.last, startsWith('ps1.'));
      expect(api.posts, isNot(contains('/auth/phone-signin/claim')));
      expect(find.byType(NativeNavigation), findsNothing);
      expect(await custody.store.readDeviceId(), isNull);
      // Approval arrives as a hint on the socket; status is then rechecked.
      api.status = 'approved';
      socket.controller.add('{"v":1,"t":"changed"}');
      await settle();
      expect(api.posts, contains('/auth/phone-signin/claim'));
      expect(api.claimKind, 'desktop');
      expect(api.claimPlatform, {
        'browser': null,
        'os': 'linux',
        'name': null,
      });
      expect(await custody.store.readDeviceId(), api.device);
      expect(await custody.keystore.ensureKey(), api.adoptedPub);
      expect(find.byType(NativeNavigation), findsOneWidget);
      await shot(t, 'desktop-phone-approved-signed-in');
      expect(socket.closed, isTrue);
      expect(accountRealtime, 0, reason: 'phone socket is a separate seam');
      expect(api.badSignature, isFalse);
      expect(
        api.posts.where((p) => !p.startsWith('/auth/phone-signin/')),
        isEmpty,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'desktop phone sign-in, restart renew and logout through the composed root',
    (t) async {
      t.view.physicalSize = const Size(1100, 1500);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final api = FakeApi(DateTime.now().millisecondsSinceEpoch);
      final vault = MemVault();
      final custody = DesktopCustody(
        backend: SecretVaultKeyBackend(vault, 'memory (synthetic)'),
        vault: vault,
        state: MemCell(),
      );
      final platform = CustodyDesktopPlatform(
        DesktopOs.linux,
        custody,
        FileImportJournal(MemCell()),
      );
      expect(platform.authReady, isFalse, reason: 'root must not need it');

      Future<void> settle() async {
        for (var i = 0; i < 20; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
      }

      Future<void> boot() async {
        await t.pumpWidget(
          RepaintBoundary(
            key: pixels,
            child: buildDesktopRoot(
              os: DesktopOs.linux,
              platform: platform,
              transport: _transport(api),
            ),
          ),
        );
        await settle();
      }

      // Cold start, nothing stored: no network, phone button offered, and no
      // "unavailable" frame even though authReady is false.
      await boot();
      expect(api.posts, isEmpty);
      expect(find.byKey(const Key('desktop-unavailable')), findsNothing);
      expect(find.text('Sign in with your phone'), findsOneWidget);

      // QR request -> status (approved) -> claim -> adopt -> signed in.
      // Status is 'approved' on the first check, so the watch never opens its
      // WebSocket (the hard-coded connector is not exercised).
      await t.tap(find.text('Sign in with your phone'));
      await settle();
      expect(api.posts.first, '/auth/phone-signin/begin');
      expect(api.posts, contains('/auth/phone-signin/status'));
      expect(api.posts, contains('/auth/phone-signin/claim'));
      expect(api.claimKind, 'desktop');
      expect(api.claimPlatform, {
        'browser': null,
        'os': 'linux',
        'name': null,
      });
      expect(api.phoneSigs, greaterThanOrEqualTo(2));
      expect(await custody.store.readDeviceId(), api.device);
      expect(await custody.keystore.ensureKey(), api.adoptedPub);
      expect(await custody.phoneCustody.read(), isNull);
      expect(find.byType(NativeNavigation), findsOneWidget);
      expect(find.text('Sign in with your phone'), findsNothing);
      // Honest tier line comes from the real custody.
      expect(
        (await custody.protection()).tier,
        DesktopProtectionTier.osEncrypted,
      );

      // App restart: a new root over the same custody renews through the
      // desktop endpoints with the adopted key.
      api.posts.clear();
      await t.pumpWidget(const SizedBox());
      await boot();
      expect(api.posts, ['/auth/desktop/challenge', '/auth/desktop/renew']);
      expect(api.desktopSigs, 1);
      expect(find.byType(NativeNavigation), findsOneWidget);

      // Logout: desktop endpoint, local material kept until the 204.
      api.posts.clear();
      api.logoutStatus = 500;
      final nav = t.widget<NativeNavigation>(find.byType(NativeNavigation));
      nav.history!.navigate('settings');
      await settle();
      expect(
        find.textContaining('OS-encrypted storage. memory (synthetic)'),
        findsOneWidget,
      );
      await shot(t, 'desktop-settings-protection');
      await t.tap(find.byKey(const Key('browser-sign-out')));
      await settle();
      expect(api.posts, contains('/auth/desktop/logout'));
      expect(await custody.store.readDeviceId(), api.device);
      expect(find.byType(NativeNavigation), findsOneWidget);
      expect(
        find.text('Could not sign out. You are still signed in. Try again.'),
        findsOneWidget,
      );
      expect(find.text('Signing out...'), findsNothing);
      await shot(t, 'desktop-logout-failed-still-signed-in');
      expect(
        t
            .widget<OutlinedButton>(find.byKey(const Key('browser-sign-out')))
            .onPressed,
        isNotNull,
        reason: 'retry is enabled',
      );

      api.logoutStatus = 204;
      api.posts.clear();
      await t.tap(find.byKey(const Key('browser-sign-out')));
      await settle();
      expect(api.posts, contains('/auth/desktop/logout'));
      expect(await custody.store.readDeviceId(), isNull);
      expect(find.text('Sign in with your phone'), findsOneWidget);

      // Whole run: real signatures all verified; no other client kind's routes.
      expect(api.badSignature, isFalse);
      // status, claim, renew, failed logout, confirmed logout.
      expect(api.signaturesChecked, 5);
      expect(api.phoneSigs, 2);
      expect(api.desktopSigs, 3);
      expect(
        api.posts.where(
          (p) => p.contains('/auth/native') || p.contains('/auth/extension'),
        ),
        isEmpty,
      );
      expect(t.takeException(), isNull);
    },
  );
}
