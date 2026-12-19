import 'dart:async';

import 'workspace_sync_pump.dart';

/// Lifecycle triggers for the pump. Nothing here creates data or authority.
/// Call [nudge] on unlock, reconnect and after each local write. When pending
/// intent is left after a drain, it retries with capped exponential backoff.
/// [stop] (lock, sign-out, owner or epoch change) cancels the timer and fences
/// any drain already running. It never deletes pending edits.
final class WorkspaceSyncNudger {
  WorkspaceSyncNudger({
    required this.pump,
    required this.hasPending,
    this.baseDelay = const Duration(seconds: 5),
    this.maxDelay = const Duration(minutes: 15),
    Timer Function(Duration, void Function())? timer,
  }) : _timer = timer ?? Timer.new;
  final WorkspaceSyncPump pump;

  /// Reads durable pending state. Must not throw; false on a locked store.
  final bool Function() hasPending;
  final Duration baseDelay, maxDelay;
  final Timer Function(Duration, void Function()) _timer;
  Timer? _retry;
  int _failures = 0;
  bool _running = false;

  bool get running => _running;

  Future<void> nudge() async {
    _running = true;
    _retry?.cancel();
    _retry = null;
    await pump.nudge();
    if (!_running) return;
    bool pending;
    try {
      pending = hasPending();
    } catch (_) {
      pending = false;
    }
    if (!pending) {
      _failures = 0;
      return;
    }
    final shift = _failures < 20 ? _failures : 20;
    var delay = baseDelay * (1 << shift);
    if (delay > maxDelay) delay = maxDelay;
    _failures++;
    _retry = _timer(delay, () {
      _retry = null;
      if (_running) unawaited(nudge());
    });
  }

  void _stopTimers() {
    _running = false;
    _retry?.cancel();
    _retry = null;
    _failures = 0;
  }

  void stop() {
    _stopTimers();
    pump.stop();
  }

  Future<void> stopAndDrain() {
    _stopTimers();
    return pump.stopAndDrain();
  }
}
