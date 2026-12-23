import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'qr_camera.dart';

enum PhoneScanResult { approved, denied, mismatch }

typedef PhoneScannerView = ({
  List<String>? choices,
  bool busy,
  String? error,
  PhoneScanResult? result,
  QrCameraProblem? cameraProblem,
});

final phoneScannerPresentation =
    NotifierProvider<PhoneScannerPresentation, PhoneScannerView>(
      PhoneScannerPresentation.new,
    );

/// A single mounted scan or review. Camera, parsed QR and decisions belong to
/// the owning widget and the existing authority adapter, not to this store.
final class PhoneScannerPresentation extends Notifier<PhoneScannerView> {
  @override
  PhoneScannerView build() => (
    choices: null,
    busy: false,
    error: null,
    result: null,
    cameraProblem: null,
  );

  bool get canScan =>
      !state.busy && state.result == null && state.choices == null;

  bool begin({required bool decision}) {
    if (state.busy ||
        state.result != null ||
        decision != (state.choices != null)) {
      return false;
    }
    _show(busy: true);
    return true;
  }

  void finish({
    List<String>? choices,
    String? error,
    PhoneScanResult? result,
  }) => _show(choices: choices, busy: false, error: error, result: result);

  void showError(String error) => _show(error: error);

  void cameraUnavailable(QrCameraProblem problem) {
    if (state.result == null && state.choices == null) {
      _show(error: state.error, cameraProblem: problem);
    }
  }

  void _show({
    List<String>? choices,
    bool? busy,
    String? error,
    PhoneScanResult? result,
    QrCameraProblem? cameraProblem,
  }) {
    state = (
      choices: choices == null
          ? state.choices
          : List<String>.unmodifiable(choices),
      busy: busy ?? state.busy,
      error: error,
      result: result ?? state.result,
      cameraProblem: cameraProblem ?? state.cameraProblem,
    );
  }
}
