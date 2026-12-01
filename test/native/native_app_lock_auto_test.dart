import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/native/native_app_lock.dart';
import 'package:otpanda_client/otp_notice.dart';
import 'package:otpanda_client/native/native_local_lock_recovery.dart';

// Synthetic platform replies. These prove the Dart lock flow and screen, not
// Android BiometricPrompt, keyguard or passkey provider behavior.
class _Device implements LocalLockPlatform {
  bool saved = true;
  int verifies = 0, writes = 0;
  // 'ok' | 'false' | PlatformException code | 'pending'
  String mode = 'ok';
  Completer<bool>? pending;
  @override
  Future<bool> enabled() async => saved;
  @override
  Future<bool> verify() async {
    verifies++;
    if (mode == 'pending') return pending!.future;
    if (mode == 'ok') return true;
    if (mode == 'false') return false;
    throw PlatformException(code: mode);
  }

  @override
  Future<void> setEnabled(bool v) async {
    writes++;
    saved = v;
  }
}

class _Passkey implements LocalRecoveryPlatform {
  _Passkey(this.device);
  final _Device device;
  final intents = <String>[];
  String outcome = 'UNLOCK_GRANTED';
  @override
  Future<String> start(String intent, String bearer) async {
    intents.add(intent);
    if (intent == 'local-lock-disable' && outcome == 'DISABLED') {
      device.saved = false;
    }
    return outcome;
  }

  @override
  Future<void> cancel() async {}
  @override
  Future<bool> consumeUnlock() async => true;
}

LocalLockController _controller(_Device d, [_Passkey? p]) {
  final c = LocalLockController(d);
  if (p != null) {
    c.recovery = NativeLocalLockRecovery(
      platform: p,
      bearer: () async => 'synthetic-bearer',
    );
  }
  return c;
}

Widget _app(LocalLockController c, {Brightness b = Brightness.light}) =>
    MaterialApp(
      theme: buildOtpandaTheme(b),
      builder: (context, child) => NativeAppLock(controller: c, child: child!),
      home: const Scaffold(body: Text('private-code')),
    );

Future<void> _loadFonts() async {
  final figtree = FontLoader('Figtree');
  for (final w in [400, 500, 600, 700]) {
    figtree.addFont(
      Future.value(
        ByteData.sublistView(
          File('assets/fonts/Figtree-$w.ttf').readAsBytesSync(),
        ),
      ),
    );
  }
  await figtree.load();
  final root = Platform.environment['FLUTTER_ROOT'] ?? '/tmp/flutter';
  final icons = FontLoader('MaterialIcons')
    ..addFont(
      Future.value(
        ByteData.sublistView(
          File(
            '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
          ).readAsBytesSync(),
        ),
      ),
    );
  await icons.load();
}

void main() {
  setUpAll(_loadFonts);
  testWidgets('device unlock starts by itself, once, with no button press', (
    t,
  ) async {
    final d = _Device()..mode = 'pending';
    d.pending = Completer<bool>();
    final c = _controller(d);
    await t.pumpWidget(_app(c));
    await t.pump();
    await t.pump();
    expect(d.verifies, 1);
    expect(find.text('private-code'), findsNothing);
    // Rebuilds and the system prompt pausing/resuming the app do not re-prompt.
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump();
    await t.pump();
    expect(d.verifies, 1);
    d.pending!.complete(true);
    await t.pumpAndSettle();
    expect(find.text('private-code'), findsOneWidget);
    expect(d.verifies, 1);
    c.dispose();
  });

  testWidgets('cancel or failure shows explicit Try again and Use passkey, no '
      'automatic passkey, no disable shortcut', (t) async {
    final d = _Device()..mode = 'false';
    final p = _Passkey(d);
    final c = _controller(d, p);
    await t.pumpWidget(_app(c));
    await t.pumpAndSettle();
    expect(d.verifies, 1);
    expect(p.intents, isEmpty);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Use passkey'), findsOneWidget);
    expect(find.textContaining('Turn off'), findsNothing);
    // Returning from the background on the failed screen does not re-prompt.
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(d.verifies, 1);
    // Explicit retry prompts again and can succeed.
    d.mode = 'ok';
    await t.tap(find.text('Try again'));
    await t.pumpAndSettle();
    expect(d.verifies, 2);
    expect(find.text('private-code'), findsOneWidget);
    c.dispose();
  });

  testWidgets('explicit Use passkey after failure unlocks once', (t) async {
    final d = _Device()..mode = 'false';
    final p = _Passkey(d);
    final c = _controller(d, p);
    await t.pumpWidget(_app(c));
    await t.pumpAndSettle();
    await t.tap(find.text('Use passkey'));
    await t.pumpAndSettle();
    expect(p.intents, ['local-unlock-once']);
    expect(find.text('private-code'), findsOneWidget);
    c.dispose();
  });

  for (final code in ['unsupported_os', 'no_secure_lock', 'unavailable']) {
    testWidgets('device unlock unavailable ($code) starts the passkey '
        'automatically, once', (t) async {
      final d = _Device()..mode = code;
      final p = _Passkey(d)..outcome = 'USER_CANCELLED';
      final c = _controller(d, p);
      await t.pumpWidget(_app(c));
      await t.pumpAndSettle();
      expect(d.verifies, 1);
      expect(p.intents, ['local-unlock-once']);
      // Passkey cancelled: only the passkey is offered again, no loop.
      expect(find.text('Try passkey again'), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
      expect(find.textContaining('Turn off'), findsNothing);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpAndSettle();
      expect(p.intents, hasLength(1));
      p.outcome = 'UNLOCK_GRANTED';
      await t.tap(find.text('Try passkey again'));
      await t.pumpAndSettle();
      expect(p.intents, hasLength(2));
      expect(find.text('private-code'), findsOneWidget);
      c.dispose();
    });
  }

  testWidgets('unavailable with no passkey route says so and does not loop', (
    t,
  ) async {
    final d = _Device()..mode = 'no_secure_lock';
    final c = _controller(d);
    await t.pumpWidget(_app(c));
    await t.pumpAndSettle();
    expect(d.verifies, 1);
    expect(find.textContaining('not set up'), findsOneWidget);
    final notice = t.widget<OtpNotice>(find.byKey(const Key('lock-error')));
    expect(notice.severity, OtpNoticeSeverity.error);
    expect(notice.effectiveDismiss, OtpNoticeDismiss.persistent);
    expect(find.byTooltip('Dismiss'), findsNothing);
    c.dispose();
  });

  test('stale prompt answer after a session change cannot unlock', () async {
    final d = _Device()..mode = 'pending';
    d.pending = Completer<bool>();
    final c = _controller(d);
    await c.load();
    final f = c.unlock();
    c.sessionChanged();
    d.pending!.complete(true);
    await f;
    expect(c.locked, true);
    expect(c.busy, false);
    // The new lock entry is allowed its own single automatic prompt.
    d.mode = 'ok';
    await c.autoUnlock();
    expect(c.locked, false);
    expect(d.verifies, 2);
    c.dispose();
  });

  test('settings: passkey disable stays reachable when device verification '
      'is unavailable', () async {
    final d = _Device();
    final p = _Passkey(d)..outcome = 'DISABLED';
    final c = _controller(d, p);
    await c.load();
    await c.unlock(); // unlocked
    d.mode = 'no_secure_lock';
    await c.change(false);
    expect(c.enabled, true);
    expect(c.passkeyDisableOffered, true);
    expect(d.writes, 0);
    await c.disableWithPasskey();
    expect(p.intents, ['local-lock-disable']);
    expect(c.enabled, false);
    expect(c.locked, false);
    expect(c.passkeyDisableOffered, false);
    c.dispose();
  });

  testWidgets(
    'settings row shows the passkey disable button only when offered',
    (t) async {
      final d = _Device();
      final p = _Passkey(d)..outcome = 'DISABLED';
      final c = _controller(d, p);
      await c.load();
      await c.unlock();
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(body: LocalLockSetting(controller: c)),
        ),
      );
      expect(find.text('Turn off with a passkey'), findsNothing);
      d.mode = 'unavailable';
      await c.change(false);
      await t.pump();
      expect(find.text('Turn off with a passkey'), findsOneWidget);
      await t.tap(find.text('Turn off with a passkey'));
      await t.pumpAndSettle();
      expect(c.enabled, false);
      c.dispose();
    },
  );

  for (final b in Brightness.values) {
    for (final w in [320.0, 390.0]) {
      for (final state in ['unlocking', 'failed', 'unavailable']) {
        testWidgets('lock screen render ${b.name} $w $state', (t) async {
          t.view.physicalSize = Size(w, 700);
          t.view.devicePixelRatio = 1;
          addTearDown(t.view.reset);
          final d = _Device();
          final p = _Passkey(d)..outcome = 'USER_CANCELLED';
          d.mode = switch (state) {
            'unlocking' => 'pending',
            'failed' => 'false',
            _ => 'no_secure_lock',
          };
          d.pending = Completer<bool>();
          final c = _controller(d, p);
          await t.pumpWidget(_app(c, b: b));
          if (state == 'unlocking') {
            // The spinner animates forever, so settle by fixed pumps.
            for (var i = 0; i < 4; i++) {
              await t.pump(const Duration(milliseconds: 100));
            }
          } else {
            await t.pumpAndSettle();
          }
          expect(find.text('OTPanda is locked'), findsOneWidget);
          // Glyph rasterization is Linux-specific; state assertions run everywhere.
          if (Platform.isLinux) {
            await expectLater(
              find.byType(MaterialApp),
              matchesGoldenFile(
                'goldens/lock_${state}_${b.name}_${w.toInt()}.png',
              ),
            );
          }
          expect(t.takeException(), isNull);
          c.dispose();
        });
      }
    }
  }
}
