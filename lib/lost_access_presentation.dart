import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Steps of the flow. The host can select an entry step, never complete it.
enum LostAccessStage {
  choose,
  startEmail,
  startCode,
  requested,
  finishEmail,
  finishCode,
  done,
  unsure,
}

typedef LostAccessScope = ({
  Object epoch,
  LostAccessStage initialStage,
  DateTime? availableAt,
});
typedef LostAccessView = ({
  LostAccessStage stage,
  bool busy,
  String? error,
  DateTime? availableAt,
});

final lostAccessPresentation = NotifierProvider.autoDispose
    .family<LostAccessPresentation, LostAccessView, LostAccessScope>(
      LostAccessPresentation.new,
    );

/// One mounted route and one recovery bridge. This view holds no address,
/// proof, or passkey material, and its date is feedback, not the wait gate.
final class LostAccessPresentation extends Notifier<LostAccessView> {
  final LostAccessScope scope;
  LostAccessPresentation(this.scope);

  @override
  LostAccessView build() => (
    stage: scope.initialStage,
    busy: false,
    error: null,
    availableAt: scope.availableAt,
  );

  bool begin() {
    if (state.busy) return false;
    state = (
      stage: state.stage,
      busy: true,
      error: null,
      availableAt: state.availableAt,
    );
    return true;
  }

  void showStage(LostAccessStage stage, {DateTime? availableAt}) => state = (
    stage: stage,
    busy: false,
    error: null,
    availableAt: availableAt ?? state.availableAt,
  );

  void fail(String error) => state = (
    stage: state.stage,
    busy: false,
    error: error,
    availableAt: state.availableAt,
  );
}
