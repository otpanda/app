import 'dart:async';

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
  const OtpauthScannerPage({super.key});
  @override
  State<OtpauthScannerPage> createState() => _ScannerState();
}

class _ScannerState extends State<OtpauthScannerPage> {
  ScannerStatus? status;
  QrCameraProblem? problem;
  bool done = false;

  void _say(String m) {
    final next = ScannerStatus(
      m == PhoneSigninQr.wrongScannerNotice
          ? OtpNoticeSeverity.warning
          : OtpNoticeSeverity.error,
      m,
    );
    if (mounted && status != next) setState(() => status = next);
  }

  void onText(String text) {
    try {
      _onText(text);
    } catch (_) {
      _say('That QR code could not be processed. Try again.');
    }
  }

  void _onText(String text) {
    if (done) return;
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
    if (mounted) setState(() => problem = p);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Scan setup QR code')),
    body: Stack(
      fit: StackFit.expand,
      children: [
        if (problem == null)
          QrCameraView(onText: onText, onError: onProblem)
        else
          Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                problem == QrCameraProblem.permissionDenied
                    ? 'Camera permission is off. Allow camera access in settings, or go back and enter the setup key by hand.'
                    : 'The camera is not available. Go back and enter the setup key by hand.',
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ScannerOverlay(
          instruction: 'Point the camera at the QR code shown by the service. The image is read on this device only.',
          status: status,
        ),
      ],
    ),
  );
}
