import 'otp_notice.dart';

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'content_width.dart';

import 'phone_signin_qr.dart';
import 'phone_signin_result.dart';
import 'phone_signin_scanner_presentation.dart';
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
  final _providers = ProviderContainer();
  PhoneScannerPresentation get _view =>
      _providers.read(phoneScannerPresentation.notifier);
  PhoneSigninQr? _request;

  @override
  void initState() {
    super.initState();
    final pending = widget.initialRequest;
    if (pending != null) {
      scheduleMicrotask(() => unawaited(scanRequest(pending)));
    }
  }

  Future<void> scan(String text) async {
    if (!mounted || !_view.canScan) return;
    final qr = PhoneSigninQr.parse(text);
    if (qr == null) {
      _view.showError('This is not a supported OTPanda phone sign-in code.');
      return;
    }
    await scanRequest(qr);
  }

  Future<void> scanRequest(PhoneSigninQr qr) async {
    if (!mounted || !_view.begin(decision: false)) return;
    try {
      final values = await widget.onScan(qr);
      if (values.length != 3 ||
          values.toSet().length != 3 ||
          values.any((v) => !RegExp(r'^\d{6}$').hasMatch(v))) {
        throw const FormatException();
      }
      if (mounted) {
        _request = qr;
        _view.finish(choices: values);
      }
    } catch (_) {
      if (mounted) {
        _view.finish(
          error:
              'This sign-in request is no longer available. Scan a new code.',
        );
      }
    }
  }

  Future<void> decide(String? number) async {
    final qr = _request;
    if (!mounted || qr == null || !_view.begin(decision: true)) return;
    try {
      final status = await widget.onDecide(qr, number);
      if (status != 'approved' && status != 'denied') {
        throw const FormatException();
      }
      if (mounted) {
        _view.finish(
          result: status == 'approved'
              ? PhoneScanResult.approved
              : number == null
              ? PhoneScanResult.denied
              : PhoneScanResult.mismatch,
        );
        _request = null;
      }
    } catch (_) {
      if (mounted) {
        _view.finish(
          error: 'Could not confirm the request. Check its status before trying again.',
        );
      }
    }
  }

  void _cameraUnavailable(QrCameraProblem problem) {
    if (mounted) _view.cameraUnavailable(problem);
  }

  @override
  void dispose() {
    _request = null;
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
    final (choices: values, :busy, :error, :result, :cameraProblem) = view;
    return Scaffold(
      appBar: AppBar(title: const Text('Sign in another device')),
      body: SafeArea(
        child: result != null
            ? PhoneSigninResult(
                message: switch (result) {
                  PhoneScanResult.approved =>
                    'Sign-in approved. Continue on the other device.',
                  PhoneScanResult.denied =>
                    'Sign-in denied. The other device was not signed in.',
                  PhoneScanResult.mismatch =>
                    'The number did not match. Sign-in was denied.',
                },
                approved: result == PhoneScanResult.approved,
              )
            : values != null
            ? ContentWidth(
                child: ListView(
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
                          message: error,
                          dismiss: OtpNoticeDismiss.manual,
                        ),
                      ),
                  ],
                ),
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
