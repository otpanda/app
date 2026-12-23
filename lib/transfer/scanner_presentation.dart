import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../qr_camera.dart';
import '../scanner_overlay.dart';

typedef TransferScannerView = ({
  ScannerStatus? status,
  QrCameraProblem? problem,
});

final transferScannerPresentation =
    NotifierProvider<TransferScannerPresentation, TransferScannerView>(
      TransferScannerPresentation.new,
    );

/// Progress and camera notices only. Raw QR text and collected credentials
/// belong to the scan workflow, not this presentation scope.
final class TransferScannerPresentation extends Notifier<TransferScannerView> {
  @override
  TransferScannerView build() => (status: null, problem: null);

  void notice(ScannerStatus status) {
    if (state.problem == null && state.status != status) {
      state = (status: status, problem: null);
    }
  }

  void cameraFailed(QrCameraProblem problem) {
    if (state.problem == null) state = (status: state.status, problem: problem);
  }
}
