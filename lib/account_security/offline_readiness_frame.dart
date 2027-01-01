import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The readiness read's generation and whether one is running. Both lived in
/// the page's State, so only the page could see them (app#669).
@immutable
class OfflineReadinessFrame {
  const OfflineReadinessFrame({this.epoch = 0, this.busy = false});

  /// Bumped for every read, so a reply from an older generation is discarded.
  final int epoch;
  final bool busy;

  OfflineReadinessFrame copyWith({int? epoch, bool? busy}) =>
      OfflineReadinessFrame(
        epoch: epoch ?? this.epoch,
        busy: busy ?? this.busy,
      );
}

final offlineReadinessFrame =
    NotifierProvider<OfflineReadinessFrameController, OfflineReadinessFrame>(
      OfflineReadinessFrameController.new,
    );

class OfflineReadinessFrameController extends Notifier<OfflineReadinessFrame> {
  @override
  OfflineReadinessFrame build() => const OfflineReadinessFrame();

  /// Starts a new generation and returns it.
  int bump() {
    final next = state.epoch + 1;
    state = state.copyWith(epoch: next);
    return next;
  }

  void busy(bool value) {
    if (state.busy == value) return;
    state = state.copyWith(busy: value);
  }
}
