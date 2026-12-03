import 'dart:async';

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
/// status card for anything else. Info and success cards disappear after
/// [autoHide]; warnings and errors stay until the status changes.
class ScannerOverlay extends StatefulWidget {
  const ScannerOverlay({
    super.key,
    required this.instruction,
    this.status,
    this.autoHide = const Duration(seconds: 4),
  });

  final String instruction;
  final ScannerStatus? status;
  final Duration autoHide;

  /// Widest the bar and card get, so they stay compact on desktop and web.
  static const double maxWidth = 440;

  @override
  State<ScannerOverlay> createState() => _ScannerOverlayState();
}

class _ScannerOverlayState extends State<ScannerOverlay> {
  Timer? _timer;
  bool _visible = true;

  @override
  void initState() {
    super.initState();
    _arm();
  }

  @override
  void didUpdateWidget(ScannerOverlay old) {
    super.didUpdateWidget(old);
    if (old.status != widget.status) {
      _visible = true;
      _arm();
    }
  }

  void _arm() {
    _timer?.cancel();
    final s = widget.status;
    if (s == null) return;
    if (s.severity == OtpNoticeSeverity.info ||
        s.severity == OtpNoticeSeverity.success) {
      _timer = Timer(widget.autoHide, () {
        if (mounted) setState(() => _visible = false);
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.status;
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
              if (s != null && _visible) ...[
                OtpNotice(
                  key: const Key('scanner-status'),
                  message: s.message,
                  severity: s.severity,
                  dismiss: OtpNoticeDismiss.persistent,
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
                  widget.instruction,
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
