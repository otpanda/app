import 'otp_notice.dart';

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'content_width.dart';

import 'phone_signin_qr.dart';
import 'phone_signin_result.dart';
import 'qr_camera.dart';

/// Only opened by the Account & security phone sign-in entry. A captured QR
/// never approves anything: onScan binds it and supplies the three choices.
class PhoneSigninScanner extends StatefulWidget {
  const PhoneSigninScanner({
    super.key,
    required this.onScan,
    required this.onDecide,
    this.cameraBuilder,
    this.initialRequest,
  });
  final PhoneSigninQr? initialRequest;
  final Future<List<String>> Function(PhoneSigninQr) onScan;
  final Future<String> Function(PhoneSigninQr, String?) onDecide;
  final Widget Function(void Function(String), void Function(QrCameraProblem))?
  cameraBuilder;
  @override
  State<PhoneSigninScanner> createState() => _PhoneSigninScannerState();
}

class _PhoneSigninScannerState extends State<PhoneSigninScanner> {
  PhoneSigninQr? request;
  List<String>? choices;
  bool busy = false, done = false;
  String? error, result;
  bool approved = false;
  QrCameraProblem? cameraProblem;
  @override
  void initState() {
    super.initState();
    final pending = widget.initialRequest;
    if (pending != null) unawaited(scanRequest(pending));
  }

  Future<void> scan(String text) async {
    if (busy || request != null || done) return;
    final qr = PhoneSigninQr.parse(text);
    if (qr == null) {
      setState(
        () => error = 'This is not a supported OTPanda phone sign-in code.',
      );
      return;
    }
    await scanRequest(qr);
  }

  Future<void> scanRequest(PhoneSigninQr qr) async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final values = await widget.onScan(qr);
      if (values.length != 3 ||
          values.toSet().length != 3 ||
          values.any((v) => !RegExp(r'^\d{6}$').hasMatch(v))) {
        throw const FormatException();
      }
      if (mounted) {
        setState(() {
          request = qr;
          choices = List.unmodifiable(values);
        });
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => error =
              'This sign-in request is no longer available. Scan a new code.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> decide(String? number) async {
    if (busy || done || request == null) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final status = await widget.onDecide(request!, number);
      if (status != 'approved' && status != 'denied') {
        throw const FormatException();
      }
      if (mounted) {
        setState(() {
          done = true;
          approved = status == 'approved';
          result = status == 'approved'
              ? 'Sign-in approved. Continue on the other device.'
              : number == null
              ? 'Sign-in denied. The other device was not signed in.'
              : 'The number did not match. Sign-in was denied.';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => error = 'Could not confirm the request. Check its status before trying again.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final values = choices;
    return Scaffold(
      appBar: AppBar(title: const Text('Sign in another device')),
      body: SafeArea(
        child: done
            ? PhoneSigninResult(message: result!, approved: approved)
            : values != null
            ? ContentWidth(child: ListView(
                padding: const EdgeInsets.all(24),
                children: [
                  const Icon(Icons.phonelink_lock, size: 48),
                  const SizedBox(height: 20),
                  Text(
                    'Match the number',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Choose the number shown on the device you are signing in. If you did not start this request, deny it.',
                  ),
                  const SizedBox(height: 24),
                  for (final number in values)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: FilledButton.icon(
                        onPressed: busy ? null : () => decide(number),
                        icon: const Icon(Icons.check),
                        label: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          child: Text(
                            number,
                            style: Theme.of(context).textTheme.titleLarge
                                ?.copyWith(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onPrimary,
                                ),
                          ),
                        ),
                      ),
                    ),
                  OutlinedButton.icon(
                    onPressed: busy ? null : () => decide(null),
                    icon: const Icon(Icons.close),
                    label: const Text('Deny request'),
                  ),
                  if (busy)
                    const Padding(
                      padding: EdgeInsets.all(16),
                      child: Center(child: CircularProgressIndicator()),
                    ),
                  if (error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 16),
                      child: OtpNotice(
                        message: error!,
                        dismiss: OtpNoticeDismiss.persistent,
                      ),
                    ),
                ],
              ))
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
                      child: Text(
                        error ?? 'Scan the phone sign-in QR code on the device you want to sign in. This does not approve it yet.',
                        style: const TextStyle(color: Colors.white),
                      ),
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}
