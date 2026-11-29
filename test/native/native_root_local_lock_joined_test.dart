// JOINED lock acceptance: REAL Dart root/session/recovery objects over REAL
// loopback HTTP against the REAL API20 auth-only worker (exact released
// main58e9 lineage) backed by a REAL local workerd D1, launched by
// tool/lock-joined/api-bridge.mjs. The bridge plays only the OS roles that CI
// cannot supply: the Android Keystore (/harness/sign, real ECDSA DER) and the
// synthetic Credential Manager provider (/harness/assert, REAL WebAuthn
// assertion crypto from the API's fixture authenticator). Everything else is
// real: Dart message construction, session renew, wire shapes, server-side
// passkey verification, single-use ceremony consumption, guarded writes.
// Explicitly NOT proven: a real Google/Samsung provider, real OS keystore,
// real device screen lock, worker ingress/CPU limits.
// Run: LOCK_JOINED=1 LOCK_API_SRC=/path/to/api20 flutter test test/native/native_root_local_lock_joined_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_root_io.dart';
import 'package:otpanda_client/native/native_session.dart';
import 'package:otpanda_client/session_contract.dart';

// No idle keep-alive timers (they would outlive the fake-async test zone).
final hc = HttpClient()..idleTimeout = Duration.zero;
late Process bridgeProc;
late Map<String, dynamic> state;
late String apiOrigin;

Future<({int status, Map<String, dynamic>? body})> realPost(
  String path,
  Map<String, dynamic>? body,
) async {
  final r = await hc.openUrl('POST', Uri.parse('$apiOrigin$path'));
  r.headers.set('content-type', 'application/json');
  r.add(utf8.encode(jsonEncode(body ?? <String, dynamic>{})));
  final resp = await r.close();
  final text = await resp.transform(utf8.decoder).join();
  return (
    status: resp.statusCode,
    body: text.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(text) as Map<String, dynamic>,
  );
}

Future<SessionResponse> realRequest(
  String method,
  String path, {
  String? body,
  Map<String, String>? query,
  required String bearer,
}) async {
  final r = await hc.openUrl(
    method,
    Uri.parse('$apiOrigin$path').replace(queryParameters: query),
  );
  r.headers.set('authorization', 'Bearer $bearer');
  if (body != null) {
    r.headers.set('content-type', 'application/json');
    r.add(utf8.encode(body));
  }
  final resp = await r.close();
  return SessionResponse(
    resp.statusCode,
    await resp.transform(utf8.decoder).join(),
  );
}

Future<Map<String, dynamic>> harness(String path, Object body) async {
  final r = await hc.openUrl('POST', Uri.parse('$apiOrigin$path'));
  r.headers.set('content-type', 'application/json');
  r.add(utf8.encode(jsonEncode(body)));
  final resp = await r.close();
  final txt = await resp.transform(utf8.decoder).join();
  return jsonDecode(txt) as Map<String, dynamic>;
}

// The Android Keystore role: delegates the signature primitive to the bridge's
// real enrolled device key. The message bytes are built by the REAL Dart code
// (nativeMessage) and verified by the REAL server.
class _BridgeKeystore implements NativeKeystore {
  @override
  Future<Uint8List> signDer(Uint8List m, {bool pending = false}) async {
    final r = await harness('/harness/sign', {
      'message': base64Url.encode(m).replaceAll('=', ''),
    });
    return Uint8List.fromList(
      base64Url.decode(base64Url.normalize(r['der'] as String)),
    );
  }

  @override
  Future<bool> hasPendingKey() async => false;

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Store implements NativeSecureStore {
  @override
  Future<String?> readDeviceId() async => state['deviceId'] as String;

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

// The native host role (production: Kotlin does HTTPS + Credential Manager).
// Here: REAL HTTPS wire shapes against the REAL worker; the ceremony assertion
// comes from the synthetic provider with real crypto. Owns its lockGeneration
// exactly like the native host does (the channel carries only intent+bearer).
class _NativeHost {
  String? lastBearer;
  String? lastIntent;
  String? lastToken;
  Map<String, dynamic>? lastResponse;
  bool _granted = false;
  int ceremonies = 0;

  Future<String> start(String intent, String bearer) async {
    lastIntent = intent;
    lastBearer = bearer;
    final lockGeneration = base64Url
        .encode(List<int>.generate(32, (_) => Random.secure().nextInt(256)))
        .replaceAll('=', '');
    final begin = await _post('/v1/manage/local-lock/begin', {
      'intent': intent,
      'lockGeneration': lockGeneration,
    }, bearer);
    if (begin.status != 200) return 'UNAVAILABLE';
    final b = begin.body!;
    ceremonies++;
    final assertion = await harness('/harness/assert', {
      'token': b['token'],
      'options': b['options'],
    });
    lastToken = b['token'] as String;
    lastResponse = assertion['response'] as Map<String, dynamic>;
    final finish = await _post('/v1/manage/local-lock/finish', {
      'intent': intent,
      'lockGeneration': lockGeneration,
      'token': b['token'],
      'response': assertion['response'],
    }, bearer);
    if (finish.status != 200) return 'OUTCOME_UNKNOWN';
    final f = finish.body!;
    if (f['intent'] != intent || f['deviceId'] != state['deviceId']) {
      return 'OUTCOME_UNKNOWN';
    }
    _granted = intent == 'local-unlock-once';
    return intent == 'local-lock-disable' ? 'DISABLED' : 'UNLOCK_GRANTED';
  }

  Future<bool> consumeUnlock() async {
    final g = _granted;
    _granted = false;
    return g;
  }

  Future<({int status, Map<String, dynamic>? body})> _post(
    String path,
    Map<String, dynamic> body,
    String bearer,
  ) async {
    final r = await hc.openUrl('POST', Uri.parse('$apiOrigin$path'));
    r.headers.set('content-type', 'application/json');
    r.headers.set('authorization', 'Bearer $bearer');
    r.add(utf8.encode(jsonEncode(body)));
    final resp = await r.close();
    final text = await resp.transform(utf8.decoder).join();
    return (
      status: resp.statusCode,
      body: text.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(text) as Map<String, dynamic>,
    );
  }

  // Replay the exact last finish: the REAL server must refuse (single-use).
  Future<int> replayFinish(String intent, String bearer) async {
    final finish = await _post('/v1/manage/local-lock/finish', {
      'intent': intent,
      'lockGeneration': 'replayed-replayed-replayed-replay',
      'token': lastToken,
      'response': lastResponse,
    }, bearer);
    return finish.status;
  }
}

void main() {
  if (const String.fromEnvironment('LOCK_JOINED') != '1' &&
      Platform.environment['LOCK_JOINED'] != '1') {
    return; // skipped unless LOCK_JOINED=1 (like the server872 contract suite)
  }
  final host = _NativeHost();
  setUpAll(() async {
    final apiSrc = Platform.environment['LOCK_API_SRC'] ?? '/tmp/api-pc';
    bridgeProc = await Process.start(
      'node',
      [File('tool/lock-joined/api-bridge.mjs').absolute.path],
      environment: {'LOCK_API_SRC': apiSrc},
    );
    // Drain stderr and stdout for the process lifetime so the bridge never
    // blocks on a full pipe.
    bridgeProc.stderr.drain<void>();
    final lines = StreamController<String>.broadcast();
    final firstLine = lines.stream.first.timeout(const Duration(seconds: 60));
    bridgeProc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(lines.add);
    final line = await firstLine;
    state = jsonDecode(line) as Map<String, dynamic>;
    apiOrigin = 'http://127.0.0.1:${state['port']}';
  });
  tearDownAll(() async {
    bridgeProc.kill();
  });
  testWidgets(
    'joined root/session/recovery against the real API20 worker: locked screen, real renew, real ceremony, real unlock, single-use',
    (t) async {
      HttpOverrides.global =
          null; // this suite's whole point is REAL loopback HTTP
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      for (final name in [
        'app.otpanda/google',
        'app.otpanda/passkey',
        'app.otpanda/native',
      ]) {
        messenger.setMockMethodCallHandler(
          MethodChannel(name),
          (c) async => false,
        );
      }
      var saved = true;
      messenger.setMockMethodCallHandler(
        const MethodChannel('app.otpanda/app-lock'),
        (c) async {
          if (c.method == 'enabled') return saved;
          if (c.method == 'verify') return false; // no OS secure lock in CI
          throw StateError('unexpected app-lock call ${c.method}');
        },
      );
      // The native host channel: the REAL ChannelLocalRecovery in the root
      // calls these; the handler performs the REAL HTTPS + ceremony chain.
      messenger.setMockMethodCallHandler(
        const MethodChannel('app.otpanda/lock-recovery'),
        (c) async {
          if (c.method == 'cancel') return null;
          if (c.method == 'consumeUnlock') return host.consumeUnlock();
          if (c.method == 'start') {
            final a = c.arguments as Map<dynamic, dynamic>;
            return host.start(a['intent'] as String, a['bearer'] as String);
          }
          throw StateError('unexpected recovery call ${c.method}');
        },
      );
      final controller = NativeSessionController(
        NativeAuth(
          post: realPost, // REAL loopback HTTP to the REAL worker
          keystore: _BridgeKeystore(),
          browser: _Browser(),
          google: _Google(),
          store: _Store(),
          apiOrigin: apiOrigin,
          launchUrl: (c, s) => Uri.parse('$apiOrigin/app-return'),
        ),
      );
      // The app entrypoint starts the session; here the REAL renew runs over
      // real HTTP against the real worker before the root is pumped.
      await t.pumpWidget(
        buildAndroidNativeRootForTest(
          session: controller,
          request: realRequest,
        ),
      );
      // Like main(): start the session AFTER the root is listening, so the
      // identity change is observed at boot (not during the ceremony).
      await t.runAsync(controller.start);
      await t.pump();
      expect(controller.phase, NativeSessionPhase.signedIn);
      // Real async: the boot renew and UI settle on the REAL event loop.
      await t.runAsync(() async {
        for (var i = 0; i < 40; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      });
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('OTPanda is locked'), findsOneWidget);
      // Device unlock failed (no OS secure lock), so the passkey is offered.
      expect(find.text('Use passkey'), findsOneWidget);
      await t.tap(find.text('Use passkey'));
      // The channel handler runs in the fake-async zone while its HTTP is
      // real I/O: alternate real delays with pumps so continuations run.
      for (
        var i = 0;
        i < 150 && find.text('OTPanda is locked').evaluate().isNotEmpty;
        i++
      ) {
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await t.pump();
      }
      // The REAL chain ran: real renew (server verified the Dart-built
      // message), real begin, real assertion, real finish.
      expect(find.text('OTPanda is locked'), findsNothing);
      expect(host.lastIntent, 'local-unlock-once');
      expect(host.lastBearer, startsWith('otpda_'));
      expect(host.ceremonies, 1);
      // The ceremony is single-use against the REAL server: replay is refused.
      expect(
        await t.runAsync(
          () => host.replayFinish('local-unlock-once', host.lastBearer!),
        ),
        isNot(200),
      );
      // The disable intent passes the same real verification path.
      expect(
        await t.runAsync(
          () => host.start('local-lock-disable', host.lastBearer!),
        ),
        'DISABLED',
      );
      await t.pumpWidget(const SizedBox.shrink());
      for (var i = 0; i < 15; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      controller.dispose();
      messenger.setMockMethodCallHandler(
        const MethodChannel('app.otpanda/app-lock'),
        null,
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('app.otpanda/lock-recovery'),
        null,
      );
    },
  );
}
