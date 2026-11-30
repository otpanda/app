import 'package:material_ui/material_ui.dart';

/// Shared, accessible feedback. Errors are alerts; notices use a calm info style.
class OtpError extends StatelessWidget {
  const OtpError(this.message, {super.key, this.notice = false});

  final String message;
  final bool notice;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final background = notice
        ? colors.secondaryContainer
        : colors.errorContainer;
    final foreground = notice
        ? colors.onSecondaryContainer
        : colors.onErrorContainer;
    return Semantics(
      liveRegion: true,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: foreground.withValues(alpha: 0.4)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              notice ? Icons.info_outline : Icons.error_outline,
              color: foreground,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(message, style: TextStyle(color: foreground)),
            ),
          ],
        ),
      ),
    );
  }
}

const recoveryProtectionNotice =
    'Extra verification protects normal sign-in. If Email-only recovery is on, '
    'anyone who controls your email can still recover the account after the 7-day wait, '
    'without an existing passkey or signed-in device.';
