import 'package:material_ui/material_ui.dart';

import 'otp_notice.dart';

/// One piece of feedback in the browser-extension autofill dialog. The dialog
/// itself is web-only (JS interop); the wording and severities live here so
/// the VM tests can pin them.
class AutofillFeedback {
  const AutofillFeedback(this.message, this.severity);
  final String message;
  final OtpNoticeSeverity severity;

  /// Failures and "do something" prompts stay until dismissed or replaced.
  /// Confirmations and plain information fade.
  bool get sticky =>
      severity == OtpNoticeSeverity.error ||
      severity == OtpNoticeSeverity.warning;

  static const loadFailed = AutofillFeedback(
    'Could not load sites. Refresh to try again.',
    OtpNoticeSeverity.error,
  );
  static const unavailable = AutofillFeedback(
    'Autofill is not available in this preview.',
    OtpNoticeSeverity.error,
  );
  static const changeFailed = AutofillFeedback(
    'Could not change website access. Refresh and try again.',
    OtpNoticeSeverity.error,
  );
  static const removeFailed = AutofillFeedback(
    'Could not remove website access. Try again.',
    OtpNoticeSeverity.error,
  );
  static const removed = AutofillFeedback(
    'Autofill website access is off.',
    OtpNoticeSeverity.success,
  );

  static AutofillFeedback truncated(Object requested, int total) =>
      AutofillFeedback(
        'Showing the first $requested of $total matching sites.',
        OtpNoticeSeverity.info,
      );

  /// The browser's answer to the permission request.
  static AutofillFeedback forAllow(String result) => switch (result) {
    'granted' => const AutofillFeedback(
      'Autofill is on for the sites you allowed.',
      OtpNoticeSeverity.success,
    ),
    'declined' => const AutofillFeedback(
      'No new website access was allowed.',
      OtpNoticeSeverity.info,
    ),
    'none' => const AutofillFeedback(
      'No matching saved sites yet.',
      OtpNoticeSeverity.info,
    ),
    'needs-gesture' || 'refresh' => const AutofillFeedback(
      'Refresh, then press Allow autofill again.',
      OtpNoticeSeverity.warning,
    ),
    _ => changeFailed,
  };

  /// The result of removing website access.
  static AutofillFeedback forRevoke(Object? result) =>
      result == true || result == 'removed' || result == 'none'
      ? removed
      : removeFailed;
}

/// Inline feedback inside the dialog: the shared notice, not plain text.
class AutofillFeedbackNotice extends StatelessWidget {
  const AutofillFeedbackNotice({
    super.key,
    required this.feedback,
    required this.onDismiss,
  });
  final AutofillFeedback feedback;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) => OtpNotice(
    message: feedback.message,
    severity: feedback.severity,
    dismiss: feedback.sticky
        ? OtpNoticeDismiss.manual
        : const OtpNoticeDismiss.autoAfter(autofillFeedbackFade),
    onDismiss: onDismiss,
  );
}

/// How long a confirmation or information line stays before it fades.
const autofillFeedbackFade = Duration(seconds: 4);
