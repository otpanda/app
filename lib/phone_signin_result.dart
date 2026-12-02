import 'package:material_ui/material_ui.dart';

/// Final state of the "Sign in another device" screens: a large centered
/// icon above the message. Approved reads as success; denied does not.
class PhoneSigninResult extends StatelessWidget {
  const PhoneSigninResult({
    super.key,
    required this.message,
    required this.approved,
  });

  final String message;
  final bool approved;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              approved ? Icons.check_circle : Icons.cancel,
              key: Key(
                approved ? 'signin-result-approved' : 'signin-result-denied',
              ),
              size: 96,
              color: approved ? scheme.primary : scheme.error,
              semanticLabel: approved ? 'Approved' : 'Denied',
            ),
            const SizedBox(height: 24),
            Text(
              message,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ],
        ),
      ),
    );
  }
}
