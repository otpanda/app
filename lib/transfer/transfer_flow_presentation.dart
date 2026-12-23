import 'package:flutter_riverpod/flutter_riverpod.dart';

typedef TransferFlowView = ({bool busy, String message});

final transferFlowPresentation =
    NotifierProvider<TransferFlowPresentation, TransferFlowView>(
      TransferFlowPresentation.new,
    );

/// Main Transfer screen feedback and a per-saver gate for opening import UI.
/// The reader, scanner results and reviewed credentials stay with the workflow.
final class TransferFlowPresentation extends Notifier<TransferFlowView> {
  @override
  TransferFlowView build() => (busy: false, message: '');

  bool begin() {
    if (state.busy) return false;
    state = (busy: true, message: state.message);
    return true;
  }

  void finish() => state = (busy: false, message: state.message);
  void notice(String message) => state = (busy: state.busy, message: message);
}
