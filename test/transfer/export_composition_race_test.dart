import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
// (flutter_test)/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/native/foreground_settle.dart';
import 'package:otpanda_client/native/native_passkey.dart';
import 'package:otpanda_client/transfer/android_export_saver.dart';
import 'package:otpanda_client/transfer/export_pages.dart';
import 'package:otpanda_client/transfer/export_seal.dart';
import 'package:otpanda_client/transfer/export_transport.dart';
import 'package:otpanda_client/transfer/qr_view.dart';
import 'package:otpanda_client/transfer/sealed_export_source.dart';

// SYNTHETIC composition proof (no device, no Credential Manager, no emulator):
// the real ExportCodesPage, real SealedSeedExportSource and real
// PasskeyExportTransport, with the root's `current` composition (a
// ForegroundSettle fed by the same lifecycle events as the page, plus an owner
// flag standing in for lock / logout / account switch). Only the passkey source
// and the network are faked. The real order of lifecycle events on Android is
// NOT proven here; each scenario scripts one possible order.

Map<String, dynamic> _fx() => jsonDecode(
  File('test/transfer/fixtures/export-scenario.json').readAsStringSync(),
) as Map<String, dynamic>;
final _tok = 'otpda_${'A' * 55}';
final _ch = 'B' * 43;
const _now = 1000000;

class _Server {
  _Server(this.s);
  final Map<String, dynamic> s;
  int begins = 0, finishes = 0;
  Future<({int status, Map<String, dynamic>? body})> post(
    String path,
    Map<String, dynamic> body,
  ) async {
    if (path.endsWith('export-begin')) {
      begins++;
      return (
        status: 200,
        body: {
          'token': _tok,
          'options': {
            'rpId': 'otpanda.github.io',
            'userVerification': 'required',
            'challenge': _ch,
            'allowCredentials': [
              {'id': 'abc'},
            ],
          },
          'expiresAt': _now + 60000,
          'ownerId': s['owner'],
          'deviceId': s['device'],
          'generation': s['generation'],
          'entries': s['begin'],
          'unavailable': <String>[],
        },
      );
    }
    finishes++;
    return (status: 200, body: s['response'] as Map<String, dynamic>);
  }
}

/// The credential reply is delivered while the app is in [during]; the app is
/// resumed [resumeAfter] later (never when null).
class _ScriptedPk implements PasskeyAssertionSource {
  _ScriptedPk(this.t, this.during, this.resumeAfter);
  final WidgetTester t;
  final List<AppLifecycleState> during;
  final Duration? resumeAfter;
  static Completer<void>? gate;
  @override
  bool get available => true;
  @override
  Future<String?> get(String requestJson) async {
    final g = gate;
    if (g != null) await g.future;
    for (final st in during) {
      t.binding.handleAppLifecycleStateChanged(st);
    }
    if (resumeAfter != null) {
      Future<void>.delayed(
        resumeAfter!,
        () =>
            t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
      );
    }
    return '{"id":"c","rawId":"c","type":"public-key","response":{"clientDataJSON":"a","authenticatorData":"b","signature":"c","userHandle":null}}';
  }
}

void main() {
  ForegroundSettle? lastFg;
  late Map<String, dynamic> s;
  setUp(() => s = _fx());
  ExportEphemeralKey key() => ExportEphemeralKey.fromScalarForTest(
    BigInt.parse(hex(unb64u(s['clientScalar'] as String)), radix: 16),
  );

  // [settle]: the fix (exportCurrent) versus the old plain check (importCurrent).
  Future<(_Server, List<String>, bool Function())> open(
    WidgetTester t, {
    required List<AppLifecycleState> during,
    Duration? resumeAfter = const Duration(milliseconds: 50),
    required bool settle,
    bool Function()? owner,
    ExportFileSaverLive? saveLive,
  }) async {
    final fg = ForegroundSettle();
    lastFg = fg;
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    fg.update(AppLifecycleState.resumed);
    final obs = _Obs(fg);
    t.binding.addObserver(obs);
    addTearDown(() => t.binding.removeObserver(obs));
    var live = true;
    final sv = _Server(s);
    final saved = <String>[];
    Future<bool> current() async {
      if (settle) await fg.settled();
      return live && (owner?.call() ?? true) && fg.resumed;
    }

    final tr = PasskeyExportTransport(
      post: sv.post,
      passkeys: _ScriptedPk(t, during, resumeAfter),
      current: current,
      identity: () async => ExportIdentity.native(
        ownerId: s['owner'] as String,
        deviceId: s['device'] as String,
        generation: s['generation'] as int,
      ),
      nowMs: () => _now,
    );
    await t.pumpWidget(
      MaterialApp(
        theme: buildOtpandaTheme(Brightness.light),
        home: ExportCodesPage(
          entries: SealedSeedExportSource(tr, newKey: key),
          saveFileLive: saveLive,
          saveFile: (name, text) async {
            saved.add(name);
            return true;
          },
          newUuid: () => '00000000-0000-4000-8000-000000000000',
        ),
      ),
    );
    await t.pump();
    return (sv, saved, () => live = false);
  }

  testWidgets(
    'OLD plain check, reply while inactive: back to the format menu (the reported symptom), no finish',
    (t) async {
      final (sv, saved, _) = await open(
        t,
        during: [AppLifecycleState.inactive],
        settle: false,
      );
      await t.tap(find.text('Google Authenticator'));
      await t.pump(const Duration(milliseconds: 200));
      await t.pump();
      expect(find.text('Cancelled. Nothing was shown.'), findsOneWidget);
      expect(find.byType(QrView), findsNothing);
      expect(sv.finishes, 0);
      expect(saved, isEmpty);
    },
  );

  testWidgets('FIX, reply while inactive then resumed: QR shown, one finish', (
    t,
  ) async {
    final (sv, _, _) = await open(
      t,
      during: [AppLifecycleState.inactive],
      settle: true,
    );
    await t.tap(find.text('Google Authenticator'));
    await t.pump(const Duration(milliseconds: 200));
    await t.pump();
    expect(find.textContaining('Cancelled'), findsNothing);
    expect(find.byType(QrView), findsWidgets);
    expect(sv.begins, 1);
    expect(sv.finishes, 1);
  });

  testWidgets('FIX, file format: saved once after the late resume', (t) async {
    final (sv, saved, _) = await open(
      t,
      during: [AppLifecycleState.inactive],
      settle: true,
    );
    await t.tap(find.text('Aegis'));
    await t.pump(const Duration(milliseconds: 200));
    await t.pumpAndSettle();
    expect(saved, ['otpanda-aegis.json']);
    expect(sv.finishes, 1);
  });

  testWidgets(
    'FIX but never resumes after inactive: cancelled, no finish, nothing saved',
    (t) async {
      final (sv, saved, _) = await open(
        t,
        during: [AppLifecycleState.inactive],
        resumeAfter: null,
        settle: true,
      );
      await t.tap(find.text('Aegis'));
      await t.pump(const Duration(seconds: 4));
      await t.pump();
      expect(sv.finishes, 0);
      expect(saved, isEmpty);
      expect(find.byType(QrView), findsNothing);
    },
  );

  for (final st in [AppLifecycleState.hidden, AppLifecycleState.paused]) {
    testWidgets(
      'passkey UI takes the app to ${st.name} before any secret exists: attempt kept, QR only after resume, one finish',
      (t) async {
        final (sv, _, _) = await open(
          t,
          during: [AppLifecycleState.inactive, st],
          settle: true,
        );
        await t.tap(find.text('Google Authenticator'));
        await t.pump(const Duration(milliseconds: 10));
        expect(
          find.byType(QrView),
          findsNothing,
          reason: 'nothing before resume',
        );
        expect(sv.finishes, 0, reason: 'finish is not posted while hidden');
        await t.pump(const Duration(milliseconds: 200));
        await t.pump();
        expect(find.byType(QrView), findsWidgets);
        expect(sv.begins, 1);
        expect(sv.finishes, 1);
      },
    );

    testWidgets(
      '${st.name} while the sheet is still up (reply pending), then reply and resume: kept, one finish',
      (t) async {
        _ScriptedPk.gate = Completer<void>();
        addTearDown(() => _ScriptedPk.gate = null);
        final (sv, _, _) = await open(
          t,
          during: [AppLifecycleState.inactive],
          settle: true,
        );
        await t.tap(find.text('Google Authenticator'));
        await t.pump(const Duration(milliseconds: 10));
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        t.binding.handleAppLifecycleStateChanged(st);
        await t.pump(const Duration(seconds: 5));
        expect(sv.finishes, 0);
        expect(find.byType(QrView), findsNothing);
        _ScriptedPk.gate!.complete();
        await t.pump(const Duration(milliseconds: 200));
        await t.pump();
        expect(find.byType(QrView), findsWidgets);
        expect(sv.finishes, 1);
      },
    );

    testWidgets(
      '${st.name} before any secret, then the person goes Back: Back ends the attempt: no finish, no QR, nothing saved',
      (t) async {
        _ScriptedPk.gate = Completer<void>();
        addTearDown(() => _ScriptedPk.gate = null);
        final (sv, saved, _) = await open(
          t,
          during: [AppLifecycleState.inactive],
          settle: true,
        );
        await t.tap(find.text('Google Authenticator'));
        await t.pump(const Duration(milliseconds: 10));
        t.binding.handleAppLifecycleStateChanged(st);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await t.pump();
        await t.tap(find.byIcon(Icons.arrow_back));
        await t.pump();
        _ScriptedPk.gate!.complete();
        await t.pump(const Duration(seconds: 1));
        expect(find.byType(QrView), findsNothing);
        expect(saved, isEmpty);
        expect(sv.finishes, 0, reason: 'Back ended the attempt: no finish');
      },
    );
  }

  testWidgets('secrets held (QR on screen), then paused: wiped, QR gone', (
    t,
  ) async {
    final (_, _, _) = await open(
      t,
      during: [AppLifecycleState.inactive],
      settle: true,
    );
    await t.tap(find.text('Google Authenticator'));
    await t.pump(const Duration(milliseconds: 200));
    await t.pump();
    expect(find.byType(QrView), findsWidgets);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await t.pump();
    // Frames are off while paused; wipe is verified once frames resume: the
    // QR must not come back, and the secrets are gone.
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump();
    expect(find.byType(QrView), findsNothing);
    expect(find.textContaining('Hidden.'), findsOneWidget);
  });

  testWidgets(
    'Back while the settle wait is running (reply came while inactive, app not yet resumed): no finish',
    (t) async {
      final (sv, saved, _) = await open(
        t,
        during: [AppLifecycleState.inactive],
        resumeAfter: const Duration(milliseconds: 800),
        settle: true,
      );
      await t.tap(find.text('Google Authenticator'));
      await t.pump(const Duration(milliseconds: 100));
      await t.tap(find.byIcon(Icons.arrow_back));
      await t.pump(const Duration(seconds: 2));
      expect(sv.finishes, 0);
      expect(saved, isEmpty);
      expect(find.byType(QrView), findsNothing);
    },
  );

  testWidgets(
    'page disposed while the sheet is up: no finish after the late reply',
    (t) async {
      _ScriptedPk.gate = Completer<void>();
      addTearDown(() => _ScriptedPk.gate = null);
      final (sv, saved, _) = await open(
        t,
        during: [AppLifecycleState.inactive],
        settle: true,
      );
      await t.tap(find.text('Aegis'));
      await t.pump(const Duration(milliseconds: 50));
      await t.pumpWidget(const SizedBox());
      _ScriptedPk.gate!.complete();
      await t.pump(const Duration(seconds: 2));
      expect(sv.finishes, 0);
      expect(saved, isEmpty);
    },
  );

  testWidgets(
    'lock / logout / account switch before the reply: cancelled, no finish, nothing shown',
    (t) async {
      var ownerOk = true;
      final (sv, saved, _) = await open(
        t,
        during: [AppLifecycleState.inactive],
        settle: true,
        owner: () => ownerOk,
      );
      await t.tap(find.text('Google Authenticator'));
      await t.pump(const Duration(milliseconds: 10));
      ownerOk = false; // lock, sign-out or other account while the sheet is up
      await t.pump(const Duration(milliseconds: 300));
      await t.pumpAndSettle();
      expect(sv.finishes, 0);
      expect(saved, isEmpty);
      expect(find.byType(QrView), findsNothing);
      expect(find.text('Cancelled. Nothing was shown.'), findsOneWidget);
    },
  );

  // JOINED: real ExportCodesPage + real AndroidExportSaver on a mocked
  // app.otpanda/export-file channel + the root's saver predicate
  // (page operation live AND foreground settle AND owner). Synthetic channel,
  // no SAF and no device.
  group('real saver channel, root predicate', () {
    const ch = MethodChannel('app.otpanda/export-file');
    late List<String> calls;
    late Completer<void> chooser;
    late AppLifecycleState Function() afterChoose;
    Duration? resumeAfter;
    void mock(WidgetTester t) {
      calls = [];
      chooser = Completer<void>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ch, (c) async {
            calls.add(c.method);
            if (c.method == 'choose') {
              await chooser.future;
              t.binding.handleAppLifecycleStateChanged(afterChoose());
              if (resumeAfter != null) {
                Future<void>.delayed(
                  resumeAfter!,
                  () => t.binding.handleAppLifecycleStateChanged(
                    AppLifecycleState.resumed,
                  ),
                );
              }
              return 'ticket-1';
            }
            if (c.method == 'commit') return true;
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(ch, null),
      );
    }

    // The saver exactly as the root composes it.
    ExportFileSaverLive rootSaver() {
      final saver = AndroidExportSaver(ch);
      return (name, text, live) => saver.save(name, text, () async {
        if (!live()) return false;
        await lastFg!.settled();
        return live() && lastFg!.resumed && live();
      });
    }

    testWidgets(
      'paused chooser reply: 0 commits until resumed, then 1 commit and "File saved."',
      (t) async {
        mock(t);
        afterChoose = () => AppLifecycleState.paused;
        resumeAfter = const Duration(milliseconds: 300);
        await open(
          t,
          during: [AppLifecycleState.inactive],
          settle: true,
          saveLive: rootSaver(),
        );
        await t.tap(find.text('Aegis'));
        await t.pump(const Duration(milliseconds: 100));
        await t.pump(const Duration(milliseconds: 100));
        t.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.paused,
        ); // chooser took the app away
        await t.pump(const Duration(milliseconds: 300));
        expect(calls, contains('choose'));
        chooser.complete(); // result delivered, app still paused
        await t.pump(const Duration(milliseconds: 100));
        expect(
          calls.where((c) => c == 'commit'),
          isEmpty,
          reason: 'no commit before resume',
        );
        expect(find.textContaining('File saved.'), findsNothing);
        await t.pump(const Duration(milliseconds: 400)); // resumed
        await t.pump();
        expect(calls.where((c) => c == 'commit').length, 1);
        expect(find.textContaining('File saved.'), findsOneWidget);
        expect(find.textContaining('Hidden.'), findsNothing);
      },
    );

    testWidgets(
      'page disposed while the chooser is open: no commit, ticket cancelled',
      (t) async {
        mock(t);
        afterChoose = () => AppLifecycleState.resumed;
        resumeAfter = null;
        await open(
          t,
          during: [AppLifecycleState.inactive],
          settle: true,
          saveLive: rootSaver(),
        );
        await t.tap(find.text('Aegis'));
        await t.pump(const Duration(milliseconds: 200));
        await t.pump(const Duration(milliseconds: 200));
        expect(calls, contains('choose'));
        await t.pumpWidget(const SizedBox());
        chooser.complete();
        await t.pump(const Duration(seconds: 1));
        expect(calls.where((c) => c == 'commit'), isEmpty);
        expect(calls, contains('cancel'));
      },
    );

    testWidgets(
      'Back before the chooser opens: chooser is never opened, 0 commits',
      (t) async {
        mock(t);
        afterChoose = () => AppLifecycleState.resumed;
        resumeAfter = null;
        await open(
          t,
          during: [AppLifecycleState.inactive],
          settle: true,
          saveLive: rootSaver(),
        );
        await t.tap(find.text('Aegis'));
        await t.pump(const Duration(milliseconds: 10));
        await t.tap(find.byIcon(Icons.arrow_back));
        await t.pump(const Duration(seconds: 1));
        chooser.complete();
        await t.pump(const Duration(seconds: 1));
        expect(calls.where((c) => c == 'commit'), isEmpty);
      },
    );
  });
}

class _Obs with WidgetsBindingObserver {
  _Obs(this.fg);
  final ForegroundSettle fg;
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => fg.update(state);
}
