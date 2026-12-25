import 'dart:io' show File, Platform;
import 'dart:ui' show ImageByteFormat;
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/foundation.dart' show ChangeNotifier;
import 'package:otpanda_client/native/android_adapters.dart';

import 'package:material_ui/material_ui.dart'
    show Checkbox, FilledButton, MaterialApp, Scaffold, SelectableText;
import 'package:otpanda_client/auth_entry.dart';
import 'package:flutter/widgets.dart' show Center, GlobalKey, Key, RepaintBoundary, Size, SizedBox, Text, Widget;
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/otp_notice.dart';
import 'package:otpanda_client/native/native_app.dart';
import 'package:otpanda_client/native/native_bridge.dart';
import 'package:otpanda_client/native/native_passkey.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_session.dart';

class _LocalWorkspaceSignal extends ChangeNotifier {
  bool available = false;
  bool get observed => hasListeners;
  bool read() => available;
  void publish(bool available) {
    this.available = available;
    notifyListeners();
  }

  NativeWorkspaceAvailability get source => (changes: this, read: read);
}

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
  String? id;
  Future<String?>? deviceRead;
  @override
  Future<String?> readDeviceId() => deviceRead ?? Future.value(id);
  @override
  Future<void> writeDeviceId(String v) async => id = v;
  @override
  Future<void> clear() async => id = null;
}

class _Br implements BrowserHandoff {
  int runs = 0;
  Uri? last;
  @override
  Future<Uri?> run(Uri u) async {
    runs++;
    last = u;
    return null;
  }
}

class _G implements GoogleIdTokenSource {
  @override
  bool get available => true;
  @override
  Future<String?> idToken({required String nonce}) async => null;
}

void main() {
  googleRecognitionTests();
  late _St st;
  late _Br br;
  late int renewStatus;
  late int googleBeginStatus;

  // The harness owns every controller it builds: dispose it so an offline
  // retry scheduled during a test never outlives the widget tree.
  NativeSessionController ctl({GoogleIdTokenSource? google}) {
    final c = NativeSessionController(
      NativeAuth(
        post: (p, b) async {
          if (p == '/auth/native/challenge') {
            return (
              status: 200,
              body: {'device_id': 'DEV', 'nonce': 'n', 'expires_at': 5},
            );
          }
          if (p == '/auth/native/renew') {
            return renewStatus == 200
                ? (
                    status: 200,
                    body: {'access': 'a', 'access_expires_at': 9999999999999},
                  )
                : (status: renewStatus, body: null);
          }
          if (p == '/auth/native/google/begin') {
            return googleBeginStatus == 200
                ? (status: 200, body: {'nonce': 'N', 'expires_at': 9})
                : (status: googleBeginStatus, body: null);
          }
          return (status: 404, body: null);
        },
        keystore: _Ks(),
        browser: br,
        google: google ?? _G(),
        store: st,
        apiOrigin: 'https://api.example',
        launchUrl: (c, s) => Uri.parse('https://x/#$c$s'),
      ),
    );
    addTearDown(c.dispose);
    return c;
  }

  setUp(() {
    st = _St();
    br = _Br();
    renewStatus = 200;
    googleBeginStatus = 200;
  });

  testWidgets(
    'cold offline local surface does not fabricate a server session',
    (t) async {
      st.id = 'DEV';
      renewStatus = 503;
      final c = ctl();
      final local = _LocalWorkspaceSignal()..available = true;
      addTearDown(local.dispose);
      await t.pumpWidget(
        NativeApp(
          controller: c,
          googleAvailable: false,
          localWorkspace: local.source,
          signedInBuilder: (_) => const SizedBox(key: Key('local-codes')),
        ),
      );
      await t.pumpAndSettle();
      expect(find.byKey(const Key('local-codes')), findsOneWidget);
      expect(c.phase, NativeSessionPhase.offline);
      expect(c.session, isNull);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'startup workspace follows proof notices without a parent frame',
    (t) async {
      final local = _LocalWorkspaceSignal();
      addTearDown(local.dispose);
      final c = ctl();
      // Keep native renewal pending, so the UI cannot be repainted by a phase
      // transition or accidentally receive a real session from this fixture.
      final renewal = Completer<String?>();
      st.deviceRead = renewal.future;
      const codes = Key('startup-local-codes');
      t.view.physicalSize = const Size(390, 820);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final screenshotDir = Platform.environment['OTP669_NATIVE_STARTUP_SHOTS'];
      if (screenshotDir != null) {
        await t.runAsync(() async {
          for (final (family, file) in [
            ('Figtree', 'Figtree-400.ttf'),
            ('BricolageGrotesque', 'BricolageGrotesque-700.ttf'),
          ]) {
            await (FontLoader(family)..addFont(
                  File('assets/fonts/$file')
                      .readAsBytes()
                      .then(ByteData.sublistView),
                ))
                .load();
          }
        });
      }
      final pixels = GlobalKey();
      Future<void> shot(String name) async {
        if (screenshotDir == null) return;
        await t.runAsync(() async {
          final boundary =
              pixels.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          final image = await boundary.toImage();
          final png = await image.toByteData(format: ImageByteFormat.png);
          await File('$screenshotDir/$name.png')
              .writeAsBytes(png!.buffer.asUint8List());
          image.dispose();
        });
      }

      Widget host(_LocalWorkspaceSignal signal) => RepaintBoundary(
        key: pixels,
        child: NativeApp(
          controller: c,
          googleAvailable: false,
          localWorkspace: signal.source,
          signedInBuilder: (_) => const Scaffold(
            key: codes,
            body: Center(child: Text('Synthetic local workspace')),
          ),
        ),
      );
      await t.pumpWidget(host(local));
      expect(c.phase, NativeSessionPhase.unknown);
      expect(find.text('Checking your session...'), findsOneWidget);
      expect(find.byKey(codes), findsNothing);
      await shot('startup-waiting');

      local.publish(true);
      await t.pumpAndSettle();
      expect(find.byKey(codes), findsOneWidget);
      await shot('startup-local-view');
      local.publish(false);
      await t.pumpAndSettle();
      expect(find.byKey(codes), findsNothing);
      expect(find.text('Checking your session...'), findsOneWidget);
      await shot('startup-withdrawn');
      expect(c.session, isNull);

      final successor = _LocalWorkspaceSignal();
      addTearDown(successor.dispose);
      await t.pumpWidget(host(successor));
      await t.pumpAndSettle();
      expect(local.observed, isFalse);
      expect(successor.observed, isTrue);
      local.publish(true);
      await t.pumpAndSettle();
      expect(find.byKey(codes), findsNothing);
      successor.publish(true);
      await t.pumpAndSettle();
      expect(find.byKey(codes), findsOneWidget);

      // A non-notifying withdrawal must be checked on the next render rather
      // than treated as permission from the cached positive notice.
      successor.available = false;
      await t.pumpWidget(host(successor));
      expect(find.byKey(codes), findsNothing);
      successor.publish(true);
      await t.pumpAndSettle();
      expect(find.byKey(codes), findsOneWidget);
      expect(c.session, isNull);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      expect(successor.observed, isFalse);
      renewal.complete(null);
      await t.pumpAndSettle();
    },
  );

  Future<void> pumpApp(
    WidgetTester t,
    NativeSessionController c, {
    bool google = true,
  }) async {
    t.view.physicalSize = const Size(390, 780);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(NativeApp(controller: c, googleAvailable: google));
    await t.pumpAndSettle();
  }

  testWidgets(
    'signed out: Google and browser buttons; browser cancel shows no error',
    (t) async {
      await pumpApp(t, ctl());
      expect(find.text('Sign in to OTPanda'), findsOneWidget);
      expect(find.byKey(const Key('native-google')), findsOneWidget);
      await t.tap(find.byKey(const Key('native-browser')));
      await t.pumpAndSettle();
      expect(br.runs, 1);
      expect(find.byKey(const Key('native-error')), findsNothing);
    },
  );

  testWidgets(
    'the native command gate ignores double taps and retired callbacks',
    (t) async {
      final first = ctl(), next = ctl();
      NativeApp host(NativeSessionController c) =>
          NativeApp(controller: c, googleAvailable: false);
      await t.pumpWidget(host(first));
      await t.pumpAndSettle();
      final saved = t
          .widget<FilledButton>(find.byKey(const Key('native-browser')))
          .onPressed!;
      saved();
      saved();
      await t.pumpAndSettle();
      expect(br.runs, 1);
      await t.pumpWidget(host(next));
      await t.pumpAndSettle();
      saved();
      await t.pumpAndSettle();
      expect(br.runs, 1);
      await t.tap(find.byKey(const Key('native-browser')));
      await t.pumpAndSettle();
      expect(br.runs, 2);
    },
  );

  testWidgets('google hidden when unavailable (F-Droid shape)', (t) async {
    await pumpApp(t, ctl(), google: false);
    expect(find.byKey(const Key('native-google')), findsNothing);
    expect(find.byKey(const Key('native-browser')), findsOneWidget);
  });

  testWidgets('stored device renews and shows signed in with Sign out', (
    t,
  ) async {
    st.id = 'DEV';
    await pumpApp(t, ctl());
    expect(find.text('You are signed in'), findsOneWidget);
    expect(find.byKey(const Key('native-signout')), findsOneWidget);
  });

  testWidgets('renew 401 shows sign-in-again and keeps state', (t) async {
    st.id = 'DEV';
    renewStatus = 401;
    await pumpApp(t, ctl());
    expect(find.text('Sign in again'), findsOneWidget);
    expect(st.id, 'DEV');
  });

  testWidgets('outage shows retry and keeps state', (t) async {
    st.id = 'DEV';
    renewStatus = 503;
    await pumpApp(t, ctl());
    expect(find.text('Cannot reach OTPanda'), findsOneWidget);
    expect(find.byKey(const Key('native-retry')), findsOneWidget);
    expect(st.id, 'DEV');
  });

  testWidgets('an outage error is an error OtpNotice with no close button', (
    t,
  ) async {
    st.id = 'DEV';
    renewStatus = 503;
    await pumpApp(t, ctl());
    final notice = t.widget<OtpNotice>(find.byKey(const Key('native-error')));
    expect(notice.severity, OtpNoticeSeverity.error);
    expect(notice.message, 'OTPanda could not be reached. Try again later.');
    expect(notice.effectiveDismiss, OtpNoticeDismiss.persistent);
    expect(find.byTooltip('Dismiss'), findsNothing);
  });

  testWidgets('error notice fits at 320px with 2x text', (t) async {
    st.id = 'DEV';
    renewStatus = 503;
    t.view.physicalSize = const Size(320, 700);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearAllTestValues);
    await t.pumpWidget(NativeApp(controller: ctl(), googleAvailable: true));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('native-error')), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  group('shared sign-in screen (same AuthEntry as web)', () {
    Future<void> pumpShared(
      WidgetTester t,
      NativeSessionController c, {
      required bool google,
    }) async {
      t.view.physicalSize = const Size(390, 900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final b = NativeSessionBridge(
        c,
        (m, p, {body, query, required bearer}) async =>
            const SessionResponse(401, '{}'),
        googleAvailable: google,
      );
      await t.pumpWidget(
        NativeApp(controller: c, googleAvailable: google, authBridge: b),
      );
      await t.pumpAndSettle();
    }

    testWidgets('shows web labels, no Sign in with browser button', (t) async {
      await pumpShared(t, ctl(), google: true);
      expect(find.text('Welcome to OTPanda.'), findsOneWidget);
      expect(find.text('Sign in with a passkey'), findsOneWidget);
      expect(find.text('Create account with a passkey'), findsOneWidget);
      expect(find.text('Remember this device'), findsNothing);
      expect(find.byType(Checkbox), findsNothing);
      expect(find.text('Sign in with browser'), findsNothing);
      expect(find.byKey(const Key('native-browser')), findsNothing);
      // Widget-test render, Linux baseline only. Not a device screenshot.
      if (Platform.isLinux) {
        await expectLater(
          find.byType(NativeApp),
          matchesGoldenFile('goldens/native_signin_390.png'),
        );
      }
    });

    testWidgets(
      'a dismissed sign-in error shows again when the next attempt fails the same way (#480)',
      (t) async {
        googleBeginStatus = 503;
        await pumpShared(t, ctl(), google: true);
        final google = find.textContaining('Google').first;
        await t.tap(google);
        await t.pumpAndSettle();
        expect(find.byKey(const Key('auth-message')), findsOneWidget);
        expect(
          t.widget<OtpNotice>(find.byKey(const Key('auth-message'))).message,
          'OTPanda could not be reached. Try again later.',
        );
        await t.tap(find.byTooltip('Dismiss'));
        await t.pumpAndSettle();
        // A dismissed notice stays mounted but renders nothing. The message
        // is a SelectableText, which find.text never matches, so assert on
        // the descendant SelectableText itself.
        expect(find.byKey(const Key('auth-message')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const Key('auth-message')),
            matching: find.byType(SelectableText),
          ),
          findsNothing,
        );
        await t.tap(google);
        await t.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const Key('auth-message')),
            matching: find.byType(SelectableText),
          ),
          findsOneWidget,
        );
        expect(
          t
              .widget<SelectableText>(
                find.descendant(
                  of: find.byKey(const Key('auth-message')),
                  matching: find.byType(SelectableText),
                ),
              )
              .data,
          'OTPanda could not be reached. Try again later.',
        );
      },
    );

    testWidgets(
      'Google provider failure offers a passkey instead; cancellation stays silent',
      (t) async {
        final source = AndroidGoogleSource(
          serverClientId: 'fixture-web-client',
        );
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        addTearDown(
          () => messenger.setMockMethodCallHandler(googleChannel, null),
        );
        var cancelled = false;
        var requests = 0;
        messenger.setMockMethodCallHandler(googleChannel, (call) async {
          if (call.method == 'available') return true;
          expect(call.method, 'idToken');
          requests++;
          if (cancelled) return null;
          throw PlatformException(
            code: 'google',
            message: 'SyntheticProviderFailure',
          );
        });
        await source.probe();
        final c = ctl(google: source);
        await pumpShared(t, c, google: true);
        await t.ensureVisible(find.text('Continue with Google'));
        await t.tap(find.text('Continue with Google'));
        await t.pumpAndSettle();
        expect(c.phase, NativeSessionPhase.signedOut);
        expect(br.runs, 0);
        final notice = find.byKey(const Key('auth-message'));
        expect(notice, findsOneWidget);
        expect(
          t.widget<OtpNotice>(notice).message,
          'Google sign-in did not complete. Try again or sign in with a passkey.',
        );
        await t.tap(find.byTooltip('Dismiss'));
        await t.pumpAndSettle();
        await t.ensureVisible(find.text('Continue with Google'));
        await t.tap(find.text('Continue with Google'));
        await t.pumpAndSettle();
        expect(
          find.descendant(of: notice, matching: find.byType(SelectableText)),
          findsOneWidget,
        );
        cancelled = true;
        await t.ensureVisible(find.text('Continue with Google'));
        await t.tap(find.text('Continue with Google'));
        await t.pumpAndSettle();
        expect(requests, 3);
        expect(c.lastError, 'cancelled');
        expect(notice, findsNothing);
        expect(c.phase, NativeSessionPhase.signedOut);
        expect(br.runs, 0);
      },
    );

    testWidgets('Google with SDK uses the OS source, not the browser', (
      t,
    ) async {
      await pumpShared(t, ctl(), google: true);
      await t.tap(find.textContaining('Google').first);
      await t.pumpAndSettle();
      expect(br.runs, 0);
    });

    testWidgets(
      'shared Google button follows actual Android probe after bridge creation',
      (t) async {
        final source = AndroidGoogleSource(
          serverClientId: 'fixture-web-client',
        );
        final methods = <String>[];
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(googleChannel, (call) async {
          methods.add(call.method);
          if (call.method == 'available') return true;
          if (call.method == 'idToken') {
            expect(call.arguments['serverClientId'], 'fixture-web-client');
            expect(call.arguments['nonce'], 'N');
            return null; // User cancellation, no real credentials.
          }
          return null;
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(googleChannel, null),
        );
        final c = NativeSessionController(
          NativeAuth(
            post: (p, b) async => (status: 200, body: {'nonce': 'N'}),
            keystore: _Ks(),
            browser: br,
            google: source,
            store: st,
            apiOrigin: 'https://api.example',
            launchUrl: (c, s) => Uri.parse('https://x/'),
          ),
        );
        addTearDown(c.dispose);
        final bridge = NativeSessionBridge(
          c,
          (m, p, {body, query, required bearer}) async =>
              const SessionResponse(401, '{}'),
          googleAvailability: () => source.available,
        );
        expect(bridge.googleAvailable, isFalse);
        await t.pumpWidget(
          NativeApp(
            controller: c,
            googleAvailable: source.available,
            authBridge: bridge,
          ),
        );
        await t.pumpAndSettle();
        // No widget rebuild after the probe: dispatch reads capability at tap.
        await source.probe();
        expect(bridge.googleAvailable, isTrue);
        await t.tap(find.textContaining('Google').first);
        await t.pumpAndSettle();
        expect(methods, ['available', 'idToken']);
        expect(br.runs, 0);
        await t.pumpWidget(const SizedBox.shrink());
      },
    );

    for (final mode in ['unavailable', 'throws', 'timeout']) {
      testWidgets('Google probe $mode retains browser fallback at tap', (
        t,
      ) async {
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final methods = <String>[];
        messenger.setMockMethodCallHandler(googleChannel, (call) async {
          methods.add(call.method);
          if (mode == 'throws') throw PlatformException(code: 'unavailable');
          if (mode == 'timeout') return Completer<bool>().future;
          return false;
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(googleChannel, null),
        );
        final source = AndroidGoogleSource(
          serverClientId: 'fixture',
          probeTimeout: const Duration(milliseconds: 20),
        );
        final c = NativeSessionController(
          NativeAuth(
            post: (p, b) async => (status: 200, body: {'nonce': 'N'}),
            keystore: _Ks(),
            browser: br,
            google: source,
            store: st,
            apiOrigin: 'https://api.example',
            launchUrl: (c, s) => Uri.parse('https://x/'),
          ),
        );
        addTearDown(c.dispose);
        final bridge = NativeSessionBridge(
          c,
          (m, p, {body, query, required bearer}) async =>
              const SessionResponse(401, '{}'),
          googleAvailability: () => source.available,
        );
        await t.pumpWidget(
          NativeApp(controller: c, googleAvailable: false, authBridge: bridge),
        );
        await t.pumpAndSettle();
        final probe = source.probe();
        await t.pump(const Duration(milliseconds: 30));
        await probe;
        expect(source.available, isFalse);
        await t.tap(find.textContaining('Google').first);
        await t.pumpAndSettle();
        expect(br.runs, 1);
        expect(methods, ['available']);
        await t.pumpWidget(const SizedBox.shrink());
      });
    }

    testWidgets('Google without SDK opens the browser handoff directly', (
      t,
    ) async {
      await pumpShared(t, ctl(), google: false);
      await t.tap(find.textContaining('Google').first);
      await t.pumpAndSettle();
      expect(br.runs, 1);
      expect(br.last!.fragment, endsWith('&provider=google&remember=1'));
    });
  });

  group('native always remembers (user policy)', () {
    late List<(String, Map<String, dynamic>)> posts;
    late _Br b2;
    NativeSessionController cap({bool googleOk = true}) {
      posts = [];
      b2 = _Br();
      return NativeSessionController(
        NativeAuth(
          post: (p, body) async {
            posts.add((p, Map<String, dynamic>.from(body)));
            if (p == '/auth/native/challenge') {
              return (
                status: 200,
                body: {'device_id': 'DEV', 'nonce': 'n', 'expires_at': 5},
              );
            }
            if (p == '/auth/native/google/begin') {
              return (status: 200, body: {'nonce': 'N', 'expires_at': 9});
            }
            if (p == '/auth/native/google/complete') {
              return (
                status: 200,
                body: {
                  'device_id': 'DEV',
                  'access': 'a',
                  'access_expires_at': 9999999999999,
                },
              );
            }
            return (status: 404, body: null);
          },
          keystore: _Ks(),
          browser: b2,
          google: _GTok(),
          store: _St(),
          apiOrigin: 'https://api.example',
          launchUrl: (c, s) => Uri.parse('https://x/#$c$s'),
        ),
      );
    }

    Map<String, dynamic> complete() =>
        posts.firstWhere((e) => e.$1 == '/auth/native/google/complete').$2;

    for (final r in <bool?>[null, false]) {
      test('controller Google, remember=$r, sends remember true', () async {
        await cap().signInWithGoogle(remember: r);
        expect(complete()['remember'], true);
      });
      test(
        'controller browser Google, remember=$r, fragment remember=1',
        () async {
          await cap().signInWithBrowser(provider: 'google', remember: r);
          expect(b2.last!.fragment, endsWith('&provider=google&remember=1'));
        },
      );
    }

    testWidgets('legacy entry Google button sends remember true', (t) async {
      final c = cap();
      t.view.physicalSize = const Size(390, 780);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(NativeApp(controller: c, googleAvailable: true));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('native-google')));
      await t.pumpAndSettle();
      expect(complete()['remember'], true);
    });

    testWidgets(
      'shared entry without SDK: browser fallback remember=1, no checkbox',
      (t) async {
        final c = cap();
        t.view.physicalSize = const Size(390, 900);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        final bridge = NativeSessionBridge(
          c,
          (m, p, {body, query, required bearer}) async =>
              const SessionResponse(401, '{}'),
          googleAvailable: false,
        );
        await t.pumpWidget(
          NativeApp(controller: c, googleAvailable: false, authBridge: bridge),
        );
        await t.pumpAndSettle();
        expect(find.byType(Checkbox), findsNothing);
        await t.tap(find.textContaining('Google').first);
        await t.pumpAndSettle();
        expect(b2.last!.fragment, endsWith('&provider=google&remember=1'));
      },
    );

    testWidgets('web AuthEntry (default) keeps a working remember checkbox', (
      t,
    ) async {
      final bridge = NativeSessionBridge(
        cap(),
        (m, p, {body, query, required bearer}) async =>
            const SessionResponse(401, '{}'),
        googleAvailable: false,
      );
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AuthEntry(
              bridge: bridge,
              status: 'signed-out',
              message: '',
              busy: false,
              run: (f) async {},
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('Remember this device'), findsOneWidget);
      expect(t.widget<Checkbox>(find.byType(Checkbox)).value, true);
      await t.tap(find.byType(Checkbox));
      await t.pumpAndSettle();
      expect(t.widget<Checkbox>(find.byType(Checkbox)).value, false);
    });
  });

  group('OS passkey sign-in', () {
    final good = {
      'token': 'tok',
      'options': {
        'rpId': 'otpanda.github.io',
        'userVerification': 'required',
        'challenge': 'A' * 43,
      },
      'expires_at': DateTime.now().millisecondsSinceEpoch + 100000,
    };
    String assertion({bool handle = true}) =>
        '{"id":"i","rawId":"i","type":"public-key","response":{"clientDataJSON":"c","authenticatorData":"a","signature":"s"${handle ? ',"userHandle":"u"' : ''}}}';
    test('request json is discoverable and UV required', () {
      final j = passkeyLoginRequestJson(
        good,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );
      expect(j, contains('"allowCredentials":[]'));
      expect(j, contains('"userVerification":"required"'));
    });
    test('wrong rp or expired begin is rejected', () {
      final now = DateTime.now().millisecondsSinceEpoch;
      expect(
        () => passkeyLoginRequestJson({
          ...good,
          'options': {...(good['options'] as Map), 'rpId': 'evil.example'},
        }, nowMs: now),
        throwsA(isA<PasskeyException>()),
      );
      expect(
        () => passkeyLoginRequestJson({...good, 'expires_at': 1}, nowMs: now),
        throwsA(isA<PasskeyException>()),
      );
    });

    Future<(NativeSessionController, List<String>)> run(
      String? raw, {
      int complete = 200,
    }) async {
      final paths = <String>[];
      final c = NativeSessionController(
        NativeAuth(
          post: (p, b) async {
            paths.add(p);
            if (p == '/auth/native/passkey/begin') {
              return (status: 200, body: Map<String, dynamic>.from(good));
            }
            if (p == '/auth/native/passkey/complete') {
              return complete == 200
                  ? (
                      status: 200,
                      body: {
                        'device_id': 'DEV',
                        'access': 'a',
                        'access_expires_at': 9999999999999,
                      },
                    )
                  : (status: complete, body: {'error': 'invalid_grant'});
            }
            return (status: 404, body: null);
          },
          keystore: _Ks(),
          browser: br,
          google: _G(),
          store: st,
          apiOrigin: 'https://api.example',
          launchUrl: (c, s) => Uri.parse('https://x/#$c$s'),
          passkeys: _Pk(raw),
        ),
      );
      await c.signInWithPasskey();
      return (c, paths);
    }

    test('success signs in and stores the device', () async {
      final (c, paths) = await run(assertion());
      expect(c.phase, NativeSessionPhase.signedIn);
      expect(st.id, 'DEV');
      expect(paths, [
        '/auth/native/passkey/begin',
        '/auth/native/passkey/complete',
      ]);
    });
    test('cancel does not call complete and leaves signed out', () async {
      final (c, paths) = await run(null);
      expect(c.phase, isNot(NativeSessionPhase.signedIn));
      expect(paths, ['/auth/native/passkey/begin']);
    });
    test('missing user handle is not posted', () async {
      final (c, paths) = await run(assertion(handle: false));
      expect(c.phase, isNot(NativeSessionPhase.signedIn));
      expect(paths, ['/auth/native/passkey/begin']);
    });
    test('opaque 401 keeps signed out, nothing stored', () async {
      final (c, _) = await run(assertion(), complete: 401);
      expect(c.phase, isNot(NativeSessionPhase.signedIn));
      expect(c.lastError, 'invalid_grant');
      expect(st.id, isNull);
    });
  });
}

class _Rec implements RecognitionStore {
  _Rec([this.value, this.failWrite = false]);
  String? value;
  bool failWrite;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String v) async {
    if (failWrite) throw StateError('x');
    value = v;
  }

  @override
  Future<void> clear() async => value = null;
}

class _GTok implements GoogleIdTokenSource {
  @override
  bool get available => true;
  @override
  Future<String?> idToken({required String nonce}) async => 'IDTOK';
}

void googleRecognitionTests() {
  group('Google remember and recognition', () {
    late _St st;
    setUp(() => st = _St());
    Future<(Map<String, dynamic>, _Rec)> run({
      required bool? remember,
      String? stored,
      Map<String, dynamic> reply = const {},
      bool failWrite = false,
    }) async {
      final rec = _Rec(stored, failWrite);
      late Map<String, dynamic> sent;
      final a = NativeAuth(
        post: (p, b) async {
          if (p == '/auth/native/google/begin') {
            return (status: 200, body: {'nonce': 'N', 'expires_at': 9});
          }
          if (p == '/auth/native/google/complete') {
            sent = Map<String, dynamic>.from(b);
            return (
              status: 200,
              body: {
                'device_id': 'DEV',
                'access': 'a',
                'access_expires_at': 9999999999999,
                ...reply,
              },
            );
          }
          return (status: 404, body: null);
        },
        keystore: _Ks(),
        browser: _Br(),
        google: _GTok(),
        store: st,
        apiOrigin: 'https://api.example',
        launchUrl: (c, s) => Uri.parse('https://x/#$c$s'),
        recognition: rec,
      );
      await a.signInWithGoogle(remember: remember);
      return (sent, rec);
    }

    test('sends remember and the stored recognition', () async {
      final (sent, _) = await run(remember: true, stored: 'REC');
      expect(sent['remember'], true);
      expect(sent['recognition'], 'REC');
      expect(sent['id_token'], 'IDTOK');
    });
    test(
      'native always remembers: false or omitted still sends true',
      () async {
        for (final r in <bool?>[false, null]) {
          final (sent, _) = await run(remember: r);
          expect(sent['remember'], true, reason: 'remember arg $r');
          expect(sent.containsKey('recognition'), isFalse);
        }
      },
    );
    test(
      'an issued recognition is stored; a storage failure keeps sign-in',
      () async {
        final (_, rec) = await run(
          remember: true,
          reply: {'recognition': 'NEW'},
        );
        expect(rec.value, 'NEW');
        final (_, r2) = await run(
          remember: true,
          reply: {'recognition': 'NEW'},
          failWrite: true,
        );
        expect(r2.value, isNull);
        expect(st.id, 'DEV');
      },
    );
    test('an over-long issued recognition is ignored', () async {
      final (_, rec) = await run(
        remember: true,
        reply: {'recognition': 'x' * 201},
      );
      expect(rec.value, isNull);
    });
  });
}

class _Pk implements PasskeyAssertionSource {
  _Pk(this.raw);
  final String? raw;
  @override
  bool get available => true;
  @override
  Future<String?> get(String requestJson) async => raw;
}
