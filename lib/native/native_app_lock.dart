import '../account_security/listenable_projection.dart';
import '../otp_notice.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:material_ui/material_ui.dart';

import '../app_theme.dart';

import 'package:flutter/services.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'native_local_lock_recovery.dart';

abstract interface class LocalLockPlatform {
  Future<bool> enabled();
  Future<bool> verify();
  Future<void> setEnabled(bool value);
}

class ChannelLocalLock implements LocalLockPlatform {
  static const channel = MethodChannel('app.otpanda/app-lock');
  @override
  Future<bool> enabled() async =>
      await channel.invokeMethod<bool>('enabled') ?? false;
  @override
  Future<bool> verify() async =>
      await channel.invokeMethod<bool>('verify') == true;
  @override
  Future<void> setEnabled(bool value) =>
      channel.invokeMethod('setEnabled', {'enabled': value});
}

class LocalLockController extends ChangeNotifier {
  LocalLockController(
    this.platform, {
    Duration? Function()? monotonic,
    DateTime Function()? wallClock,
  }) : _monotonic = monotonic ?? _stopwatchNow(),
       _wall = wallClock ?? DateTime.now;

  /// How long the app may be away, after an unlock, before it locks again.
  /// In memory only: a closed process always starts locked.
  static const graceAfterLeaving = Duration(minutes: 1);
  final Duration? Function() _monotonic;
  final DateTime Function() _wall;
  static Duration? Function() _stopwatchNow() {
    final w = Stopwatch()..start();
    return () => w.elapsed;
  }

  /// When the user left the app while it was unlocked. Cleared on resume,
  /// lock, session change and dispose. Not sliding: set once per leave.
  Duration? _leftAtMono;
  DateTime? _leftAtWall;
  Timer? _graceTimer;
  bool get mayPresent => ready && !locked && (!enabled || !_graceExpired());
  final LocalLockPlatform platform;
  NativeLocalLockRecovery? recovery;
  static String _newGeneration() => base64UrlEncode(
    List<int>.generate(32, (_) => Random.secure().nextInt(256)),
  ).replaceAll('=', '');
  String _lockGeneration = _newGeneration();
  String get lockGeneration => _lockGeneration;
  final _generationChanges = ValueNotifier(0);

  // The route projection cares about token rotation, not prompt progress or
  // status text. Notify at the write even if an OS refresh is still pending.
  Listenable get lockGenerationChanges => _generationChanges;
  void _rotate() {
    if (_disposed) return;
    _lockGeneration = _newGeneration();
    _generationChanges.value++;
  }

  Future<void> recover({required bool disable}) async {
    if (busy || !enabled || recovery == null) return;
    // Unlock-once only makes sense while locked. A passkey disable is also
    // reachable from Settings, so a user who unlocked with a passkey after the
    // device screen lock was removed can still turn the lock off.
    if (!disable && !locked) return;
    busy = true;
    error = null;
    failed = false;
    if (!disable) passkeyAttempted = true;
    _emit();
    final generation = lockGeneration;
    try {
      final outcome = await recovery!.verify(
        disable ? 'local-lock-disable' : 'local-unlock-once',
      );
      if (_disposed || generation != lockGeneration) return;
      if (outcome != (disable ? 'DISABLED' : 'UNLOCK_GRANTED')) {
        error = switch (outcome) {
          'ABORTED' || 'USER_CANCELLED' => null,
          'UNLOCK_EXPIRED' => 'Passkey unlock expired. Verify again to unlock.',
          'PASSKEY_UNAVAILABLE' => 'Passkey verification is unavailable on this device. App lock remains on.',
          'UNSUPPORTED_OS' => 'Passkey app-lock recovery requires Android 11 or later. App lock remains on.',
          'NETWORK_UNAVAILABLE' => 'No connection. App lock remains on.',
          'OUTCOME_UNKNOWN' =>
            'Could not confirm. App lock remains on. Try again.',
          'UNAUTHORIZED' => 'Session verification is unavailable. App lock remains on. Try again.',
          _ => 'Passkey verification did not complete. App lock remains on.',
        };
        failed = true;
        return;
      }
      if (disable) {
        enabled = false;
        passkeyDisableOffered = false;
      }
      if (foreground) {
        locked = false;
      } else {
        _verifiedAwaitingResume = true;
        _verifiedAt = _elapsed.elapsedMilliseconds;
      }
      _rotate();
    } catch (_) {
      failed = true;
      error = 'Passkey verification did not complete. App lock remains on.';
    } finally {
      try {
        final saved = await platform.enabled();
        if (!_disposed) {
          enabled = saved;
          if (!saved) {
            locked = false;
            _verifiedAwaitingResume = false;
            error = null;
          }
        }
      } catch (_) {
        if (!_disposed) {
          locked = true;
          error = 'Device lock state could not be confirmed. Try again.';
        }
      }
      busy = false;
      _emit();
    }
  }

  void sessionChanged() {
    recovery?.cancel().catchError((_) {});
    _clearGrace();
    _rotate();
    _verifiedAwaitingResume = false;
    if (enabled) {
      locked = true;
      _newLockEntry();
    }
    _emit();
  }

  bool ready = false, enabled = false, locked = true, busy = false;
  String? error;

  /// Device unlock was tried automatically once for this lock entry.
  bool deviceAttempted = false;

  /// Device unlock reported it cannot run here (unsupported OS, secure screen
  /// lock removed, no usable authenticator). Generic failure or cancel is NOT
  /// this: the user chose or the system declined, so no silent downgrade.
  bool deviceUnavailable = false;

  /// Passkey unlock-once was started for this lock entry.
  bool passkeyAttempted = false;

  /// The latest attempt for this lock entry ended without unlocking.
  bool failed = false;

  /// Settings should offer the passkey ceremony to turn the lock off, because
  /// device verification cannot run.
  bool passkeyDisableOffered = false;
  static const _unavailableCodes = {
    'unsupported_os',
    'no_secure_lock',
    'unavailable',
  };
  void _newLockEntry() {
    deviceAttempted = false;
    deviceUnavailable = false;
    passkeyAttempted = false;
    failed = false;
    error = null;
  }

  /// Called by the lock screen whenever it is shown. Starts at most one device
  /// unlock per lock entry, so rebuilds, the system prompt pausing the app and
  /// returning from it never loop. If device unlock is unavailable, starts at
  /// most one passkey unlock instead. After that only explicit taps retry.
  Future<void> autoUnlock() async {
    if (_disposed || !ready || !enabled || !locked || busy || !foreground) {
      return;
    }
    if (!deviceAttempted) {
      deviceAttempted = true;
      await unlock();
    } else if (deviceUnavailable && !passkeyAttempted && recovery != null) {
      await recover(disable: false);
    }
  }

  bool foreground = true;
  bool _disposed = false, _verifiedAwaitingResume = false;
  final _elapsed = Stopwatch()..start();
  int _verifiedAt = 0;
  @override
  void dispose() {
    _disposed = true;
    _clearGrace();
    recovery?.cancel().catchError((_) {});
    _generationChanges.dispose();
    super.dispose();
  }

  void _emit() {
    if (!_disposed) notifyListeners();
  }

  void resume() {
    final expired = _graceExpired();
    _clearGrace();
    foreground = true;
    if (enabled && !locked && expired) {
      _lockNow();
      _emit();
      return;
    }
    if (_verifiedAwaitingResume &&
        _elapsed.elapsedMilliseconds - _verifiedAt <= 5000) {
      _verifiedAwaitingResume = false;
      locked = false;
      error = null;
      _emit();
    } else if (locked) {
      // Wake the lock screen so it can start this lock entry's single prompt.
      _emit();
    }
  }

  Future<void> load() async {
    try {
      enabled = await platform.enabled();
      locked = enabled;
      if (locked) _newLockEntry();
      ready = true;
      error = null;
    } catch (_) {
      error = 'Device lock could not be read.';
    }
    _emit();
  }

  /// Leaving the app. If it is unlocked the lock waits for the grace period,
  /// judged on return by BOTH a monotonic and a wall clock (the longer wins),
  /// because the monotonic one stops while the device sleeps.
  void background() {
    foreground = false;
    _verifiedAwaitingResume = false;
    if (enabled && !locked && _leftAtWall == null) {
      _leftAtMono = _monotonic();
      _leftAtWall = _wall();
      _graceTimer = Timer(
        graceAfterLeaving + const Duration(milliseconds: 1),
        () {
          if (!_disposed &&
              !foreground &&
              enabled &&
              !locked &&
              _graceExpired()) {
            _lockNow();
            _emit();
          }
        },
      );
    }
  }

  void _clearGrace() {
    _graceTimer?.cancel();
    _graceTimer = null;
    _leftAtMono = null;
    _leftAtWall = null;
  }

  bool _graceExpired() {
    final m = _leftAtMono, w = _leftAtWall;
    if (w == null) return false;
    final mono = _monotonic();
    final monoAway = mono == null || m == null ? graceAfterLeaving : mono - m;
    final wallAway = _wall().difference(w);
    // Presentation and resume use the same wall/monotonic deadline. The
    // synchronous check also works when the OS suspends the timer.
    return monoAway > graceAfterLeaving ||
        wallAway > graceAfterLeaving ||
        wallAway.isNegative;
  }

  void _lockNow() {
    _clearGrace();
    locked = true;
    _newLockEntry();
    _rotate();
  }

  Future<void> unlock() async {
    if (busy) return;
    busy = true;
    error = null;
    failed = false;
    _emit();
    final generation = lockGeneration;
    var unavailable = false;
    try {
      final ok = await platform.verify();
      // A session change or lock re-entry while the system prompt was open
      // makes this answer stale. Never let it unlock the new lock entry.
      if (_disposed || generation != lockGeneration) return;
      if (ok) {
        error = null;
        if (foreground) {
          locked = false;
        } else {
          _verifiedAwaitingResume = true;
          _verifiedAt = _elapsed.elapsedMilliseconds;
        }
      } else {
        failed = true;
      }
    } on PlatformException catch (e) {
      if (_disposed || generation != lockGeneration) return;
      if (_unavailableCodes.contains(e.code)) {
        unavailable = true;
        deviceUnavailable = true;
      } else {
        failed = true;
        error = 'Not unlocked. Try device unlock again.';
      }
    } catch (_) {
      if (_disposed || generation != lockGeneration) return;
      failed = true;
      error = 'Not unlocked. Try device unlock again.';
    } finally {
      busy = false;
      _emit();
    }
    if (unavailable && locked && foreground) {
      if (recovery != null && !passkeyAttempted) {
        await recover(disable: false);
      } else if (recovery == null) {
        failed = true;
        error =
            'Device unlock is unavailable and passkey unlock is not set up.';
        _emit();
      }
    }
  }

  /// Settings path: turn the lock off with the native passkey ceremony when
  /// device verification cannot run. Native owns the effect.
  Future<void> disableWithPasskey() => recover(disable: true);

  Future<void> change(bool value) async {
    if (busy) return;
    busy = true;
    error = null;
    passkeyDisableOffered = false;
    _emit();
    try {
      if (await platform.verify()) {
        if (_disposed) return;
        await platform.setEnabled(value);
        if (_disposed) return;
        enabled = value;
        locked = enabled && !foreground;
        _verifiedAwaitingResume = enabled && !foreground;
        _verifiedAt = _elapsed.elapsedMilliseconds;
        error = null;
        _rotate();
      }
    } on PlatformException catch (e) {
      if (!value && _unavailableCodes.contains(e.code) && recovery != null) {
        passkeyDisableOffered = true;
        error = 'Device unlock is unavailable on this device. Use your passkey to turn it off.';
      } else {
        error =
            'Device lock was not changed. A secure screen lock is required.';
      }
    } catch (_) {
      error = 'Device lock was not changed. A secure screen lock is required.';
    } finally {
      busy = false;
      _emit();
    }
  }
}

typedef _LockPresentation = ({
  bool ready,
  bool locked,
  bool busy,
  bool failed,
  bool deviceUnavailable,
  bool passkeyAttempted,
  bool canPasskey,
  String? error,
});

final _localLockPresentation =
    Provider.family<_LockPresentation, LocalLockController>(
      (ref, controller) => (
        ready: controller.ready,
        locked: controller.locked,
        busy: controller.busy,
        failed: controller.failed,
        deviceUnavailable: controller.deviceUnavailable,
        passkeyAttempted: controller.passkeyAttempted,
        canPasskey: controller.recovery != null,
        error: controller.error,
      ),
    );

class NativeAppLock extends StatefulWidget {
  const NativeAppLock({
    super.key,
    required this.controller,
    required this.child,
    this.autoUnlock = true,
  });
  final LocalLockController controller;
  final Widget child;

  /// Start device unlock by itself when locked. Only the debug qualification
  /// fixture turns this off, to drive its older explicit-recovery scenarios.
  final bool autoUnlock;
  @override
  State<NativeAppLock> createState() => _NativeAppLockState();
}

class _NativeAppLockState extends State<NativeAppLock>
    with WidgetsBindingObserver {
  LocalLockController? _promptQueued;
  ProviderContainer _providers = ProviderContainer();

  void _controllerChanged() {
    // Do not defer the curtain to a later frame. The provider snapshot is
    // invalidated synchronously and sampled by the next render. The display
    // does not keep a second lock flag or change the controller.
    if (!mounted) return;
    _providers.invalidate(_localLockPresentation(widget.controller));
    setState(() {});
    _schedulePrompt();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.addListener(_controllerChanged);
    unawaited(widget.controller.load());
  }

  @override
  void didUpdateWidget(NativeAppLock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_controllerChanged);
      widget.controller.addListener(_controllerChanged);
      _providers.dispose();
      _providers = ProviderContainer();
      _promptQueued = null;
      if (!widget.controller.ready) unawaited(widget.controller.load());
    }
    _schedulePrompt();
  }

  void _schedulePrompt() {
    final controller = widget.controller;
    if (!widget.autoUnlock ||
        !controller.ready ||
        !controller.locked ||
        identical(_promptQueued, controller)) {
      return;
    }
    _promptQueued = controller;
    // This is an operation, not a display transition. A lifecycle notification
    // can make the same lock view eligible again after the app comes back.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(_promptQueued, controller)) _promptQueued = null;
      if (mounted &&
          widget.autoUnlock &&
          identical(widget.controller, controller)) {
        unawaited(controller.autoUnlock());
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_controllerChanged);
    _providers.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      widget.controller.background();
    } else {
      widget.controller.resume();
    }
  }

  @override
  Widget build(BuildContext context) {
    final view = _providers.read(_localLockPresentation(widget.controller));
    final hide = !view.ready || view.locked;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Stack(
        children: [
          Offstage(offstage: hide, child: widget.child),
          if (hide)
            Positioned.fill(
              child: _LockScreen(controller: widget.controller, view: view),
            ),
        ],
      ),
    );
  }
}

/// The lock curtain. Device unlock starts by itself; the buttons only appear
/// after it fails, so there is nothing to press on the happy path.
class _LockScreen extends StatelessWidget {
  const _LockScreen({required this.controller, required this.view});
  final LocalLockController controller;
  final _LockPresentation view;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final pal = context.pal;
    final text = Theme.of(context).textTheme;
    final canPasskey = view.canPasskey;
    // Passkey is offered only after device unlock has failed or is unavailable.
    final showChoices =
        view.ready && !view.busy && (view.failed || view.deviceUnavailable);
    final working =
        view.ready && (view.busy || (!view.failed && view.error == null));
    final String subtitle;
    if (!view.ready) {
      subtitle = 'Could not read the lock setting.';
    } else if (view.busy && view.passkeyAttempted && view.deviceUnavailable) {
      subtitle = 'Device unlock is unavailable. Verify with your passkey.';
    } else if (view.busy) {
      subtitle = 'Confirm with your fingerprint, face or screen lock.';
    } else if (view.deviceUnavailable) {
      subtitle = 'Device unlock is unavailable on this device.';
    } else if (view.failed) {
      subtitle = 'Device unlock did not complete.';
    } else {
      subtitle = 'Confirm with your fingerprint, face or screen lock.';
    }
    final deviceBtn = view.deviceUnavailable
        ? null
        : FilledButton(
            onPressed: view.busy ? null : c.unlock,
            child: const Text('Try again'),
          );
    final passkeyBtn = !canPasskey
        ? null
        : view.deviceUnavailable
        ? FilledButton(
            onPressed: view.busy ? null : () => c.recover(disable: false),
            child: Text(
              view.passkeyAttempted ? 'Try passkey again' : 'Use passkey',
            ),
          )
        : OutlinedButton(
            onPressed: view.busy ? null : () => c.recover(disable: false),
            child: const Text('Use passkey'),
          );
    return Material(
      color: pal.surface,
      child: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: pal.pale,
                        shape: BoxShape.circle,
                        border: Border.all(color: pal.softBorder),
                      ),
                      child: Icon(
                        Icons.lock_outline,
                        size: 34,
                        color: pal.accent,
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'OTPanda is locked',
                    textAlign: TextAlign.center,
                    style: text.titleLarge?.copyWith(
                      color: pal.ink,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    subtitle,
                    textAlign: TextAlign.center,
                    style: text.bodyMedium?.copyWith(color: pal.muted),
                  ),
                  if (view.error != null) ...[
                    const SizedBox(height: 16),
                    OtpNotice(
                      key: const Key('lock-error'),
                      message: view.error!,
                      dismiss: OtpNoticeDismiss.persistent,
                    ),
                  ],
                  const SizedBox(height: 24),
                  if (!view.ready)
                    FilledButton(
                      onPressed: view.busy ? null : c.load,
                      child: const Text('Retry'),
                    )
                  else if (working && !showChoices)
                    const Center(
                      child: SizedBox(
                        width: 28,
                        height: 28,
                        child: CircularProgressIndicator(strokeWidth: 3),
                      ),
                    )
                  else if (showChoices) ...[
                    ?deviceBtn,
                    if (deviceBtn != null && passkeyBtn != null)
                      const SizedBox(height: 12),
                    ?passkeyBtn,
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

typedef _DeviceUnlockState = ({
  bool enabled,
  bool ready,
  bool busy,
  String? error,
  bool passkeyDisableOffered,
});

final _deviceUnlockSetting = Provider.autoDispose
    .family<_DeviceUnlockState, LocalLockController>(
      (ref, controller) => watchProjection(
        ref,
        controller,
        () => (
          enabled: controller.enabled,
          ready: controller.ready,
          busy: controller.busy,
          error: controller.error,
          passkeyDisableOffered: controller.passkeyDisableOffered,
        ),
      ),
    );

class LocalLockSetting extends StatelessWidget {
  const LocalLockSetting({super.key, required this.controller});
  final LocalLockController controller;
  @override
  Widget build(BuildContext context) => ProviderScope(
    child: Consumer(
      builder: (context, ref, _) {
        final setting = ref.watch(_deviceUnlockSetting(controller));
        return Column(
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Device unlock'),
              subtitle: const Text(
                'Use your fingerprint, face or screen lock when you open OTPanda or return after more than a minute away. Hides app previews and blocks screenshots.',
              ),
              value: setting.enabled,
              onChanged: setting.ready && !setting.busy
                  ? controller.change
                  : null,
            ),
            if (setting.error case final error?)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: OtpNotice(
                  message: error,
                  dismiss: OtpNoticeDismiss.persistent,
                ),
              ),
            if (setting.passkeyDisableOffered)
              TextButton(
                onPressed: setting.busy ? null : controller.disableWithPasskey,
                child: const Text('Turn off with a passkey'),
              ),
          ],
        );
      },
    ),
  );
}

/// Registers a veto on every actual Navigator route, including dialogs. The
/// visual curtain lives above Navigator and cannot own a PopScope itself.
/// This app uses one root Navigator. Any future nested Navigator must also
/// install a lock observer before it can hold sensitive routes.
class LockNavigationObserver extends NavigatorObserver {
  LockNavigationObserver(this.controller) {
    controller.addListener(_changed);
  }
  final LocalLockController controller;
  final entries = <Route<dynamic>, _LockPopEntry>{};
  bool get blocked => !controller.ready || controller.locked;
  void _changed() {
    for (final e in entries.values) {
      e.canPopNotifier.value = !blocked;
    }
  }

  void _add(Route<dynamic> route) {
    if (route is ModalRoute<dynamic>) {
      final e = _LockPopEntry(!blocked);
      entries[route] = e;
      route.registerPopEntry(e);
    }
  }

  void _remove(Route<dynamic> route) {
    final e = entries.remove(route);
    if (e != null) {
      if (route is ModalRoute<dynamic>) route.unregisterPopEntry(e);
      e.canPopNotifier.dispose();
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _add(route);
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _remove(route);
  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _remove(route);
  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (oldRoute != null) _remove(oldRoute);
    if (newRoute != null) _add(newRoute);
  }

  void dispose() {
    controller.removeListener(_changed);
    for (final r in entries.keys.toList()) {
      _remove(r);
    }
  }
}

class _LockPopEntry extends PopEntry<dynamic> {
  _LockPopEntry(bool allowed) : canPopNotifier = ValueNotifier(allowed);
  @override
  final ValueNotifier<bool> canPopNotifier;
}
