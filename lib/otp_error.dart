import 'package:material_ui/material_ui.dart';

import 'otp_notice.dart';

/// Shared, accessible feedback. Errors are alerts; notices use a calm info style.
class OtpError extends StatelessWidget {
  const OtpError(
    this.message, {
    super.key,
    this.notice = false,
    this.onDismiss,
  });

  final String message;
  final VoidCallback? onDismiss;
  final bool notice;

  @override
  Widget build(BuildContext context) => OtpNotice(
    message: message,
    severity: notice ? OtpNoticeSeverity.info : OtpNoticeSeverity.error,
    dismiss: OtpNoticeDismiss.manual,
    onDismiss: onDismiss,
  );
}

const recoveryProtectionNotice =
    'If Email-only recovery is on, anyone with access to your email can request '
    'recovery without a passkey or signed-in device. After the 7-day wait, they can '
    'verify your email again and regain access by creating a new passkey.';

/// Static guidance about how the two protection settings work together.
class RecoveryProtectionNotice extends StatelessWidget {
  const RecoveryProtectionNotice({super.key});

  @override
  Widget build(BuildContext context) => const OtpNotice(
    message: recoveryProtectionNotice,
    severity: OtpNoticeSeverity.info,
    dismiss: OtpNoticeDismiss.persistent,
  );
}
