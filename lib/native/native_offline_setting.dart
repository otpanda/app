import 'package:material_ui/material_ui.dart';

import 'native_offline_enrollment.dart';

/// Show setup status, not a claim that every offline code is ready. OFF is
/// unavailable until the app can safely replace the retired workspace.
class NativeOfflineSetting extends StatelessWidget {
  const NativeOfflineSetting({super.key, required this.enrollment});
  final NativeOfflineEnrollment enrollment;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: enrollment,
    builder: (context, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text('Offline authenticator codes'),
          subtitle: Text(
            'Your own saved authenticator codes can work without a connection. Shared codes expire normally. This device keeps an encrypted local copy protected by the operating system.',
          ),
        ),
        if (enrollment.message != null)
          Text(
            enrollment.message!,
            style: Theme.of(context).textTheme.bodyMedium,
          ),
        if (enrollment.eraseUnknown && !enrollment.busy)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              onPressed: enrollment.refresh,
              child: const Text('Check offline status'),
            ),
          ),
        if (!enrollment.eraseUnknown && enrollment.confirmed)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              'Offline setup is complete on this device.',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
        if (!enrollment.eraseUnknown && !enrollment.confirmed)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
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
          ),
      ],
    ),
  );
}
