import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Requests a new sample for time-dependent presentation only. This has no
/// authority over expiry, copy checks, native periods, or timer scheduling.
final codesDisplayPulse = NotifierProvider<CodesDisplayPulse, Object>(
  CodesDisplayPulse.new,
);

final class CodesDisplayPulse extends Notifier<Object> {
  @override
  Object build() => Object();

  void tick() => state = Object();
}

/// Each layout samples this once for tiles, copy hint and Details. A pulse
/// invalidates that layout, but we do not cache a clock reading between frames.
final codesDisplayTime = Provider.autoDispose
    .family<({int Function() sample, Object pulse}), int Function()>(
      (ref, clock) => (sample: clock, pulse: ref.watch(codesDisplayPulse)),
    );
