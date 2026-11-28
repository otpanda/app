import 'package:material_ui/material_ui.dart';

import '../settings_hub.dart' show settingsDialogConstraints;
import 'signout_custody_controller.dart';

/// Asks what to do with unsynced keys before sign-out. Returns null when the
/// person dismisses or cancels: sign-out is then not forced, and the caller
/// must call SignOutController.cancel(). Shown only when the native capture
/// reports unsynced keys; unmounted until primary integrates.
Future<KeyDisposition?> showUnsyncedKeysDialog(
  BuildContext context, {
  required int count,
}) => showDialog<KeyDisposition>(
  context: context,
  builder: (c) => AlertDialog(
    key: const Key('signout-unsynced-dialog'),
    constraints: settingsDialogConstraints,
    title: Text(SignOutCopy.title(count)),
    content: SingleChildScrollView(child: Text(SignOutCopy.body)),
    actions: [
      TextButton(
        key: const Key('signout-unsynced-cancel'),
        onPressed: () => Navigator.pop(c),
        child: const Text(SignOutCopy.cancel),
      ),
      TextButton(
        key: const Key('signout-unsynced-discard'),
        onPressed: () => Navigator.pop(c, KeyDisposition.discard),
        child: const Text(SignOutCopy.discard),
      ),
      FilledButton(
        key: const Key('signout-unsynced-keep'),
        onPressed: () => Navigator.pop(c, KeyDisposition.keep),
        child: const Text(SignOutCopy.keep),
      ),
    ],
  ),
);
