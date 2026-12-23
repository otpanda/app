import 'package:flutter_riverpod/flutter_riverpod.dart';

typedef PullReloadView = ({double pulled, Object? run});

final pullReloadPresentation =
    NotifierProvider<PullReloadPresentation, PullReloadView>(
      PullReloadPresentation.new,
    );

/// Presentation for one touch-browser reload overlay. Route checks and the
/// browser reload command are not owned by this provider.
final class PullReloadPresentation extends Notifier<PullReloadView> {
  bool _startedAtTop = false;
  bool _vetoed = false;

  @override
  PullReloadView build() => (pulled: 0, run: null);

  void start({required bool atTop}) {
    if (state.run != null) return;
    _startedAtTop = atTop;
    // The page may veto this gesture before the start reaches the host.
    if (state.pulled != 0) state = (pulled: 0, run: null);
  }

  void veto() {
    if (state.run != null) return;
    _vetoed = true;
    if (state.pulled != 0) state = (pulled: 0, run: null);
  }

  void pull(double position, {required double threshold}) {
    if (state.run != null || !_startedAtTop || _vetoed) return;
    final value = position.clamp(0.0, threshold * 2);
    if (state.pulled != value) state = (pulled: value, run: null);
  }

  Object? end({required double threshold}) {
    if (state.run != null) return null;
    final fire = _startedAtTop && !_vetoed && state.pulled >= threshold;
    _startedAtTop = false;
    _vetoed = false;
    final run = fire ? Object() : null;
    if (state.pulled != 0 || run != null) state = (pulled: 0, run: run);
    return run;
  }

  void finished(Object run) {
    if (identical(state.run, run)) state = (pulled: 0, run: null);
  }
}
