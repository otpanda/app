import 'package:material_ui/material_ui.dart';

import 'native_offline_enrollment.dart';

/// Show the locally known state. Setup stays an explicit action. OFF is
/// unavailable until the app can safely replace the retired workspace.
class NativeOfflineSetting extends StatelessWidget {
  const NativeOfflineSetting({super.key, required this.enrollment});
  final NativeOfflineEnrollment enrollment;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: enrollment,
    builder: (context, _) => Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Offline authenticator codes'),
          const SizedBox(height: 8),
          const Text(
            'Your own saved authenticator codes can work without a connection. Shared codes expire normally. This device keeps an encrypted local copy protected by the operating system.',
          ),
          if (enrollment.message != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(enrollment.message!),
            ),
          if (enrollment.eraseUnknown && !enrollment.busy)
            TextButton(
              onPressed: enrollment.refresh,
              child: const Text('Check offline status'),
            ),
          if (!enrollment.eraseUnknown && enrollment.confirmed)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text('Offline codes are on.'),
            ),
          if (!enrollment.eraseUnknown && !enrollment.confirmed)
            TextButton(
              key: const Key('offline-setting-setup'),
              onPressed:
                  enrollment.owner == null ||
                      enrollment.busy ||
                      !enrollment.enabled
                  ? null
                  : enrollment.setUp,
              child: Text(
                enrollment.busy ? 'Setting up...' : 'Set up on this device',
              ),
            ),
        ],
      ),
    ),
  );
}
