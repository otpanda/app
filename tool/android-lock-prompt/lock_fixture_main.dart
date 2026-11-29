// DEBUG fixture entrypoint only: build with `flutter build apk --debug --flavor google -t tool/android-lock-prompt/lock_fixture_main.dart`.
// Never part of a release build (release builds lib/main.dart). It reads the debug-only channel "lockfx/driver", which only the debug fixture Activity registers.
//  - mode loopback (or no driver): runs no app code, so only the native host under test runs.
//  - mode dart: drives the REAL LocalLockController + NativeLocalLockRecovery + ChannelLocalRecovery/ChannelLocalLock over the REAL engine MethodChannels
//    ('app.otpanda/lock-recovery', 'app.otpanda/app-lock') into the real native hosts. The bearer is a fixed non-secret placeholder the fake API checks.
//    It does not tap the lock screen's buttons, does not use the real session/bearer path (NativeRoot, NativeSession), and uses no network.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/native/native_app_lock.dart';
import 'package:otpanda_client/native/native_local_lock_recovery.dart';

const _driver = MethodChannel('lockfx/driver');

Future<void> _log(String name, [Map<String, Object?> kv = const {}]) async {
  try {
    await _driver.invokeMethod('log', {
      'name': name,
      'kv': kv.map((k, v) => MapEntry(k, '$v')),
    });
  } catch (_) {}
}

/// Logs around the real channel adapter. It forwards every call unchanged.
class _LoggingRecovery implements LocalRecoveryPlatform {
  final _inner = ChannelLocalRecovery();
  @override
  Future<String> start(String intent, String bearer) async {
    await _log('channel_start', {'intent': intent});
    final r = await _inner.start(intent, bearer);
    await _log('outcome', {'value': r});
    return r;
  }

  @override
  Future<void> cancel() async {
    await _log('channel_cancel');
    await _inner.cancel();
  }

  @override
  Future<bool> consumeUnlock() async {
    final r = await _inner.consumeUnlock();
    await _log('consume', {'value': r});
    return r;
  }
}

/// Forwards to the real channel and logs every real device-unlock prompt request
/// and its result code (no secret is involved). Used to prove prompts are not looped.
class _LoggingLock implements LocalLockPlatform {
  final _inner = ChannelLocalLock();
  int verifies = 0;
  @override
  Future<bool> enabled() => _inner.enabled();
  @override
  Future<void> setEnabled(bool v) => _inner.setEnabled(v);
  @override
  Future<bool> verify() async {
    verifies++;
    final n = verifies;
    await _log('app_lock_verify', {'n': n, 'phase': 'start'});
    try {
      final r = await _inner.verify();
      await _log('app_lock_verify', {'n': n, 'phase': 'done', 'result': r});
      return r;
    } on PlatformException catch (e) {
      await _log('app_lock_verify', {'n': n, 'phase': 'done', 'code': e.code});
      rethrow;
    }
  }
}

AppLifecycleState? _lifecycle;

/// Real leave-and-return cycles seen by the fixture (non-resumed, then resumed).
int _returns = 0;
bool _left = false;

class _Life with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycle = state;
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _left = true;
    } else if (state == AppLifecycleState.resumed && _left) {
      _left = false;
      _returns++;
    }
    _log('lifecycle', {'state': state.name});
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  Map<dynamic, dynamic>? cfg;
  try {
    cfg = await _driver.invokeMethod<Map<dynamic, dynamic>>('config');
  } catch (_) {
    cfg = null;
  }
  if (cfg == null || cfg['mode'] != 'dart') {
    runApp(const SizedBox.shrink());
    return;
  }
  WidgetsBinding.instance.addObserver(_Life());
  // action=auto: the real lock screen widget starts device unlock BY ITSELF (no
  // button tap, no direct recover call). Older actions keep it off so their
  // explicit recover() scenarios stay a single attempt.
  final auto = cfg['action'] == 'auto' || cfg['action'] == 'auto_secure';
  final lockPlatform = _LoggingLock();
  final c = LocalLockController(lockPlatform);
  c.recovery = NativeLocalLockRecovery(
    platform: _LoggingRecovery(),
    bearer: () async => 'fixture-bearer-not-a-real-token',
  );
  String last = '';
  void state(String tag) {
    final s =
        'enabled=${c.enabled} locked=${c.locked} busy=${c.busy} error=${c.error == null ? 'none' : 'set'}';
    if (s != last || tag != 'listen') {
      last = s;
      _log('state', {
        'tag': tag,
        'enabled': c.enabled,
        'locked': c.locked,
        'busy': c.busy,
        'error': c.error == null ? 'none' : 'set',
        'unavailable': c.deviceUnavailable,
        'failed': c.failed,
        'passkeyAttempted': c.passkeyAttempted,
      });
    }
  }

  c.addListener(() => state('listen'));
  runApp(
    MaterialApp(
      home: NativeAppLock(
        controller: c,
        autoUnlock: auto,
        child: const Text('otpanda lock fixture (synthetic)'),
      ),
    ),
  );
  for (var i = 0; i < 100 && !c.ready; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  state('loaded');
  await _log('loaded', {
    'ready': c.ready,
    'enabled': c.enabled,
    'locked': c.locked,
  });
  await Future<void>.delayed(const Duration(milliseconds: 1500));
  final cancelMs = (cfg['cancelMs'] as int?) ?? 0;
  if (cancelMs > 0 && !auto) {
    Timer(Duration(milliseconds: cancelMs), () async {
      await _log('cancel_called');
      c.sessionChanged(); // the real controller's session-change path -> NativeLocalLockRecovery.cancel() -> the real channel
    });
  }
  final disable = cfg['action'] == 'disable';
  if (!auto) {
    await _log('recover_start', {'disable': disable});
    await c.recover(disable: disable);
    state('recover_done');
    await _log('recover_done', {
      'enabled': c.enabled,
      'locked': c.locked,
      'busy': c.busy,
      'error': c.error == null ? 'none' : 'set',
    });
  } else {
    await _log('auto_wait');
    // The lock screen drives the whole attempt. Wait for its own end state:
    // unlocked, or a failure/cancel that shows the explicit choices. No retry
    // or button is ever pressed here.
    for (var i = 0; i < 900; i++) {
      if (!c.busy && c.deviceAttempted && (!c.locked || c.failed)) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    state('auto_done');
    await _log('auto_done', {
      'enabled': c.enabled,
      'locked': c.locked,
      'busy': c.busy,
      'unavailable': c.deviceUnavailable,
      'failed': c.failed,
      'passkeyAttempted': c.passkeyAttempted,
      'verifies': lockPlatform.verifies,
    });
    if (cfg['action'] == 'auto_secure' && !c.locked) {
      // Unlocked by the real OS prompt. The harness now leaves the app and
      // comes back. Inside the one-minute grace (secure_grace_quick) there must
      // be NO new lock entry and NO new prompt. After more than a minute away
      // (secure_grace_expired) there must be exactly ONE new prompt.
      final expired = cfg['scenario'] == 'secure_grace_expired';
      _returns = 0;
      _left = false;
      for (var i = 0; i < 2400 && _returns < 1; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (expired) {
        for (var i = 0; i < 900; i++) {
          if (c.locked && !c.busy && c.deviceAttempted && c.failed) break;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      } else {
        // Give a wrongly started prompt time to show up before judging.
        await Future<void>.delayed(const Duration(seconds: 6));
      }
      await _log('auto_done2', {
        'locked': c.locked,
        'busy': c.busy,
        'failed': c.failed,
        'passkeyAttempted': c.passkeyAttempted,
        'verifies': lockPlatform.verifies,
        'returns': _returns,
      });
    }
  }
  try {
    await _log('app_lock_enabled', {
      'value': await ChannelLocalLock().enabled(),
    }); // the real AppLockHost over the real channel
  } catch (_) {
    await _log('app_lock_enabled', {'value': 'error'});
  }
  try {
    await _driver.invokeMethod('flagPresent');
  } catch (_) {}
  // Settled checkpoint: the controller applies an unlock grant when the app resumes (a grant earned while the app is inactive shows locked=true until then).
  // Wait (up to 30 s) until the real lifecycle is resumed, then until the controller state has been unchanged for 600 ms, and log what it settled to.
  var resumed = false;
  final settleTries = ((cfg['settleMaxMs'] as int?) ?? 30000) ~/ 100;
  for (var i = 0; i <= settleTries; i++) {
    resumed =
        (_lifecycle ?? WidgetsBinding.instance.lifecycleState) ==
        AppLifecycleState.resumed;
    if (resumed) break;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  final settleClock = Stopwatch()..start();
  var stable = 0;
  if (resumed) {
    String snap() => '${c.enabled}/${c.locked}/${c.busy}/${c.error == null}';
    var seen = snap();
    for (var i = 0; i < 100 && stable < 6; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final now = snap();
      stable = now == seen ? stable + 1 : 0;
      seen = now;
    }
  }
  await _log('settled', {
    'resumed': resumed,
    'stable': stable >= 6,
    'elapsedMs': settleClock.elapsedMilliseconds,
    'enabled': c.enabled,
    'locked': c.locked,
    'busy': c.busy,
    'error': c.error == null ? 'none' : 'set',
    'unavailable': c.deviceUnavailable,
    'failed': c.failed,
    'passkeyAttempted': c.passkeyAttempted,
  });
}
