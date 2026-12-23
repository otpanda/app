import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:material_ui/material_ui.dart';

import 'otp_notice.dart';
import 'otpauth.dart';
import 'phone_signin_qr.dart';
import 'qr_camera.dart';
import 'scanner_overlay.dart';

/// Opens a camera scanner and returns the first valid otpauth import, or null
/// if cancelled. Replaceable in tests.
typedef OtpauthScan = Future<OtpauthImport?> Function(BuildContext context);

Future<OtpauthImport?> scanOtpauth(BuildContext context) =>
    Navigator.of(context).push<OtpauthImport>(
      MaterialPageRoute(builder: (_) => const OtpauthScannerPage()),
    );

class OtpauthScannerPage extends StatefulWidget {
  const OtpauthScannerPage({super.key, this.cameraBuilder});

  final Widget Function(void Function(String), void Function(QrCameraProblem))?
  cameraBuilder;
  @override
  State<OtpauthScannerPage> createState() => _ScannerState();
}

typedef _SetupScannerView = ({ScannerStatus? status, QrCameraProblem? problem});

final _setupScannerPresentation =
    NotifierProvider<_SetupScannerPresentation, _SetupScannerView>(
      _SetupScannerPresentation.new,
    );

final class _SetupScannerPresentation extends Notifier<_SetupScannerView> {
  @override
  _SetupScannerView build() => (status: null, problem: null);

  void show(ScannerStatus status) {
    if (status != state.status) {
      state = (status: status, problem: state.problem);
    }
  }

  void cameraFailed(QrCameraProblem problem) =>
      state = (status: state.status, problem: problem);
}

class _ScannerState extends State<OtpauthScannerPage> {
  final _providers = ProviderContainer();
  _SetupScannerPresentation get _view =>
      _providers.read(_setupScannerPresentation.notifier);
  bool done = false;

  void _say(String m) {
    final next = ScannerStatus(
      m == PhoneSigninQr.wrongScannerNotice
          ? OtpNoticeSeverity.warning
          : OtpNoticeSeverity.error,
      m,
    );
    if (mounted && !done) _view.show(next);
  }

  void onText(String text) {
    try {
      _onText(text);
    } catch (_) {
      _say('That QR code could not be processed. Try again.');
    }
  }

  void _onText(String text) {
    if (!mounted ||
        done ||
        _providers.read(_setupScannerPresentation).problem != null) {
      return;
    }
    if (ModalRoute.of(context)?.isCurrent == false) return;
    if (PhoneSigninQr.belongsToFamily(text)) {
      _say(PhoneSigninQr.wrongScannerNotice);
      return;
    }
    try {
      final result = parseOtpauth(text);
      done = true;
      Navigator.of(context).pop(result);
    } on OtpauthException catch (e) {
      _say(e.message);
    }
  }

  void onProblem(QrCameraProblem p) {
    if (mounted && !done) _view.cameraFailed(p);
  }

  @override
  void dispose() {
    done = true;
    _providers.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _build(ref.watch(_setupScannerPresentation)),
    ),
  );

  Widget _build(_SetupScannerView view) => Scaffold(
    appBar: AppBar(title: const Text('Scan setup QR code')),
    body: Stack(
      fit: StackFit.expand,
      children: [
        if (view.problem == null)
          widget.cameraBuilder?.call(onText, onProblem) ??
              QrCameraView(onText: onText, onError: onProblem)
        else
          Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                view.problem == QrCameraProblem.permissionDenied
                    ? 'Camera permission is off. Allow camera access in settings, or go back and enter the setup key by hand.'
                    : 'The camera is not available. Go back and enter the setup key by hand.',
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ScannerOverlay(
          instruction: 'Point the camera at the QR code shown by the service. The image is read on this device only.',
          status: view.status,
        ),
      ],
    ),
  );
}
