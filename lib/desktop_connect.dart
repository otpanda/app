import 'otp_notice.dart';
import 'package:material_ui/material_ui.dart';

/// Confirmation side of the desktop sign-in. The web bridge keeps a
/// strictly parsed intent from the desktop's identity window. Nothing is sent
/// until the signed-in user presses Connect, and only that press calls begin.
/// A bridge that cannot do this does not implement it and no dialog appears.
abstract interface class DesktopConnectBridge {
  /// Empty, or the desktop marker of a pending intent.
  String get desktopIntent;

  /// Empty when the browser is leaving for the desktop, otherwise a reason
  /// code: expired, signin, retry, restart or unavailable.
  Future<String> connectDesktop();

  /// Drops the pending intent without calling anything.
  void cancelDesktop();
}

String desktopConnectMessage(String reason) => switch (reason) {
  'expired' || 'restart' =>
    'This request expired. Open the desktop and choose Sign in again.',
  'signin' => 'Sign in again here, then open the desktop and retry.',
  'retry' => 'Too many tries. Wait a minute and press Connect again.',
  _ => 'Could not connect the desktop. Try again.',
};

/// Shows the confirmation once for a pending intent. Returns when closed.
Future<void> showDesktopConnectDialog(
  BuildContext context,
  DesktopConnectBridge bridge,
) async {
  if (bridge.desktopIntent.isEmpty) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _DesktopConnectDialog(bridge: bridge),
  );
}

class _DesktopConnectDialog extends StatefulWidget {
  final DesktopConnectBridge bridge;
  const _DesktopConnectDialog({required this.bridge});
  @override
  State<_DesktopConnectDialog> createState() => _DesktopConnectDialogState();
}

class _DesktopConnectDialogState extends State<_DesktopConnectDialog> {
  bool busy = false;
  String message = '';

  Future<void> connect() async {
    setState(() {
      busy = true;
      message = '';
    });
    String reason;
    try {
      reason = await widget.bridge.connectDesktop();
    } catch (_) {
      reason = 'unavailable';
    }
    if (!mounted) return;
    // Empty means the page is already leaving for the desktop.
    if (reason.isEmpty) return;
    setState(() {
      busy = false;
      message = desktopConnectMessage(reason);
    });
  }

  void cancel() {
    widget.bridge.cancelDesktop();
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    constraints: const BoxConstraints(maxWidth: 400),
    title: const Text('Connect desktop app?'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'The OTPanda desktop app asked to sign in to this account. Continue only if you just chose Sign in in the desktop app on this computer.',
        ),
        if (message.isNotEmpty) ...[
          const SizedBox(height: 12),
          OtpNotice(message: message, key: const Key('desktop-connect-message'), dismiss: OtpNoticeDismiss.persistent),
        ],
      ],
    ),
    actions: [
      TextButton(
        key: const Key('desktop-connect-cancel'),
        onPressed: busy ? null : cancel,
        child: const Text('Cancel'),
      ),
      FilledButton(
        key: const Key('desktop-connect-confirm'),
        onPressed: busy ? null : connect,
        child: const Text('Connect'),
      ),
    ],
  );
}
