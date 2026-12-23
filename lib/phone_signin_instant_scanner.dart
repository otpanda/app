import 'otp_notice.dart';

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'phone_signin_qr.dart';
import 'phone_signin_result.dart';
import 'phone_signin_scanner_presentation.dart';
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
  final _providers = ProviderContainer();
  PhoneScannerPresentation get _view =>
      _providers.read(phoneScannerPresentation.notifier);

  Future<void> scan(String text) async {
    if (!mounted || !_view.canScan) return;
    final qr = PhoneSigninQr.parse(text);
    if (qr == null) {
      _view.showError('This is not a supported OTPanda sign-in code.');
      return;
    }
    if (!_view.begin(decision: false)) return;
    try {
      final status = await widget.onApprove(qr);
      if (status != 'approved') throw const FormatException();
      if (mounted) _view.finish(result: PhoneScanResult.approved);
    } on PhoneSigninUpdateRequired {
      if (mounted) {
        _view.finish(
          error: 'The other device needs the latest OTPanda update before it can be signed in this way.',
        );
      }
    } catch (_) {
      if (mounted) {
        _view.finish(
          error: 'This sign-in code is no longer valid. Show a new code on the other device and scan it again.',
        );
      }
    }
  }

  void _cameraUnavailable(QrCameraProblem problem) {
    if (mounted) _view.cameraUnavailable(problem);
  }

  @override
  void dispose() {
    _providers.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _build(context, ref.watch(phoneScannerPresentation)),
    ),
  );

  Widget _build(BuildContext context, PhoneScannerView view) {
    final (choices: _, :busy, :error, :result, :cameraProblem) = view;
    return Scaffold(
      appBar: AppBar(title: const Text('Sign in another device')),
      body: SafeArea(
        child: result == PhoneScanResult.approved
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
                          _cameraUnavailable,
                        ) ??
                        QrCameraView(
                          onText: (s) => unawaited(scan(s)),
                          onError: _cameraUnavailable,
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
                              message: error,
                              dismiss: OtpNoticeDismiss.manual,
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
