import 'package:material_ui/material_ui.dart';

import 'otp_notice.dart';

/// One message the scanner wants to show besides its instruction.
@immutable
class ScannerStatus {
  const ScannerStatus(this.severity, this.message);
  final OtpNoticeSeverity severity;
  final String message;

  @override
  bool operator ==(Object other) =>
      other is ScannerStatus &&
      other.severity == severity &&
      other.message == message;

  @override
  int get hashCode => Object.hash(severity, message);
}

/// The bottom of a camera scanner: a narrow instruction bar, and above it a
/// status card for anything else. A card stays until the status replaces it
/// (for example the next scanned QR), so progress never vanishes on its own.
class ScannerOverlay extends StatelessWidget {
  const ScannerOverlay({super.key, required this.instruction, this.status});

  final String instruction;
  final ScannerStatus? status;

  /// Widest the bar and card get, so they stay compact on desktop and web.
  static const double maxWidth = 440;

  @override
  Widget build(BuildContext context) {
    final s = status;
    return Positioned(
      left: 16,
      right: 16,
      bottom: 24,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: ScannerOverlay.maxWidth),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (s != null) ...[
                OtpNotice(
                  key: const Key('scanner-status'),
                  message: s.message,
                  severity: s.severity,
                  dismiss: OtpNoticeDismiss.manual,
                ),
                const SizedBox(height: 8),
              ],
              Container(
                key: const Key('scanner-instruction'),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.black87,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  instruction,
                  style: const TextStyle(color: Colors.white),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
