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
    'Extra verification protects normal sign-in. If Email-only recovery is on, '
    'anyone who controls your email can still recover the account after the 7-day wait, '
    'without an existing passkey or signed-in device.';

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
