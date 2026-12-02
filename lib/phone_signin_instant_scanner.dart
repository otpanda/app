import 'otp_notice.dart';

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'phone_signin_qr.dart';
import 'phone_signin_result.dart';
import 'qr_camera.dart';

/// Opened from Settings > Accounts > Sign-in methods. Scanning a valid OTPanda
/// sign-in code with this signed-in device approves it at once: no number to
/// match and no second step. The code only ever works once and expires.
class PhoneSigninInstantScanner extends StatefulWidget {
  const PhoneSigninInstantScanner({
    super.key,
    required this.onApprove,
    this.cameraBuilder,
  });
  final Future<String> Function(PhoneSigninQr) onApprove;
  final Widget Function(void Function(String), void Function(QrCameraProblem))?
  cameraBuilder;
  @override
  State<PhoneSigninInstantScanner> createState() =>
      _PhoneSigninInstantScannerState();
}

class _PhoneSigninInstantScannerState extends State<PhoneSigninInstantScanner> {
  bool busy = false, done = false;
  String? error;
  QrCameraProblem? cameraProblem;

  Future<void> scan(String text) async {
    if (busy || done) return;
    final qr = PhoneSigninQr.parse(text);
    if (qr == null) {
      setState(() => error = 'This is not a supported OTPanda sign-in code.');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final status = await widget.onApprove(qr);
      if (status != 'approved') throw const FormatException();
      if (mounted) setState(() => done = true);
    } on PhoneSigninUpdateRequired {
      if (mounted) {
        setState(
          () => error = 'The other device needs the latest OTPanda update before it can be signed in this way.',
        );
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => error = 'This sign-in code is no longer valid. Show a new code on the other device and scan it again.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Sign in another device')),
      body: SafeArea(
        child: done
            ? const PhoneSigninResult(
                message: 'Approved. Continue on the other device.',
                approved: true,
              )
            : Stack(
                fit: StackFit.expand,
                children: [
                  if (cameraProblem == null)
                    widget.cameraBuilder?.call(
                          (s) => unawaited(scan(s)),
                          (p) => setState(() => cameraProblem = p),
                        ) ??
                        QrCameraView(
                          onText: (s) => unawaited(scan(s)),
                          onError: (p) => setState(() => cameraProblem = p),
                        )
                  else
                    const Center(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                          'Camera access is unavailable. Allow camera access in Settings, then try again.',
                        ),
                      ),
                    ),
                  if (busy) const Center(child: CircularProgressIndicator()),
                  Align(
                    alignment: Alignment.bottomCenter,
                    child: Container(
                      margin: const EdgeInsets.all(16),
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: Colors.black87,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: error != null
                          ? OtpNotice(
                              message: error!,
                              dismiss: OtpNoticeDismiss.persistent,
                            )
                          : const Text(
                              'Scan the sign-in code on the device you want to sign in. Only scan a code you opened yourself.',
                              style: TextStyle(color: Colors.white),
                            ),
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}
