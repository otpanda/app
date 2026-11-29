import 'dart:async';

import 'package:flutter/widgets.dart';

/// Lets a platform result that arrives a moment before Flutter reports
/// `resumed` count as foreground.
///
/// A system sheet or chooser (the passkey sheet, the file chooser) returns its
/// result to Dart from the activity-result or credential callback, which can run
/// BEFORE the activity's onResume reaches Dart. A foreground check made right
/// at that point sees `inactive`/`hidden`/`paused` and would cancel a request
/// that is fine. [settled] waits, bounded, for `resumed`; it returns false when
/// the app is still not resumed after [timeout], so a user who really left is
/// still treated as gone. It never skips the caller's own identity checks:
/// those must be read after this returns.
class ForegroundSettle {
  ForegroundSettle({this.timeout = const Duration(seconds: 3)});
  final Duration timeout;
  bool _resumed = true;
  Completer<void>? _wake;

  bool get resumed => _resumed;

  void update(AppLifecycleState state) {
    _resumed = state == AppLifecycleState.resumed;
    if (_resumed) _release();
  }

  void _release() {
    final w = _wake;
    _wake = null;
    if (w != null && !w.isCompleted) w.complete();
  }

  Future<bool> settled() async {
    if (_resumed) return true;
    final w = _wake ??= Completer<void>();
    await w.future.timeout(timeout, onTimeout: () {});
    return _resumed;
  }

  void dispose() => _release();
}
