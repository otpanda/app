import 'package:material_ui/material_ui.dart';

import 'native_offline_enrollment.dart';

/// A plain toggle for offline codes, from state the device already knows:
/// on when enrollment confirmed and the keys are stored, off otherwise.
/// Turning it on is an explicit user gesture because it may open the OS
/// passkey prompt; no passkey ceremony runs from build, app startup or a
/// background tick. Turning it off asks once, then deletes every offline key.
class NativeOfflineSetting extends StatelessWidget {
  const NativeOfflineSetting({super.key, required this.enrollment});
  final NativeOfflineEnrollment enrollment;

  Future<void> _confirmDisable(BuildContext context) async {
    final go = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Turn off offline codes?'),
        content: const Text(
          'This deletes every offline key on this device. Your codes will no '
          'longer work without a connection. Your online codes are not affected.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('Delete offline keys'),
          ),
        ],
      ),
    );
    if (go == true) enrollment.disable();
  }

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
          if (!enrollment.eraseUnknown || enrollment.busy)
            SwitchListTile(
              key: const Key('offline-setting-toggle'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Offline codes on this device'),
              subtitle: enrollment.busy ? const Text('Working...') : null,
              // The state is local knowledge: confirmed enrollment with stored
              // keys. On starts setup (a fresh verification inside), off asks
              // once and then deletes every offline key.
              value: enrollment.confirmed,
              onChanged:
                  enrollment.owner == null ||
                      enrollment.busy ||
                      enrollment.eraseUnknown ||
                      !enrollment.enabled
                  ? null
                  : (on) => on ? enrollment.setUp() : _confirmDisable(context),
            ),
        ],
      ),
    ),
  );
}
