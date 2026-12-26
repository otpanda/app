import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../browser_session_contract.dart';
import '../read_workspace_controller.dart';
import '../session_contract.dart';
import 'host_presentation.dart';
import 'listenable_projection.dart';

/// The Codes host and the Sharing pickers borrow one workspace. Their
/// snapshots are separate so opening Codes does not build a Sharing list.
typedef AccountCodesChromeView = ({
  bool offline,
  Map<String, double>? frequency,
});

final accountCodesChrome =
    Provider.family<AccountCodesChromeView, ReadWorkspaceController>((
      ref,
      workspace,
    ) {
      _observeWorkspace(ref, workspace);
      return _readCodesChrome(workspace);
    });

AccountCodesChromeView _readCodesChrome(ReadWorkspaceController workspace) => (
  offline: workspace.offlineView,
  frequency: workspace.signedIn ? workspace.codesFrequency : null,
);

/// Only compares changes for scheduling Codes host paints. The route builds
/// from live inputs, and the bridge's commands still check live authority.
typedef AccountCodesRouteInputsView = ({
  AccountCodesChromeView chrome,
  String? owner,
  bool signedIn,
  int? sharingEpoch,
  int? importEpoch,
});

final accountCodesRouteInputs =
    Provider.family<AccountCodesRouteInputsView, ReadWorkspaceController>((
      ref,
      workspace,
    ) {
      return watchProjection(ref, workspace, () {
        final Object bridge = workspace.bridge;
        final signedIn = workspace.signedIn;
        final restored = signedIn && workspace.bridge.status == 'restored';
        return (
          chrome: _readCodesChrome(workspace),
          owner: workspace.store.ownerId,
          signedIn: signedIn,
          sharingEpoch:
              restored &&
                  bridge is SharingManagementBridge &&
                  bridge.sharingAvailable
              ? bridge.sharingEpoch
              : null,
          importEpoch:
              restored &&
                  bridge is BrowserImportBridge &&
                  bridge.importAvailable
              ? bridge.importEpoch
              : null,
        );
      });
    });

final accountSharingEntries =
    Provider.family<List<ManagedEntry>, ReadWorkspaceController>((
      ref,
      workspace,
    ) {
      _observeWorkspace(ref, workspace);
      return workspace.signedIn
          ? List.unmodifiable(
              workspace.store.entries.where((entry) => entry.manage),
            )
          : const [];
    });

void _observeWorkspace(Ref ref, ReadWorkspaceController workspace) {
  // The session bridge can change phase without publishing a new workspace.
  ref.watch(accountHost.select((view) => view.phase));
  void changed() {
    // These snapshots are read by the host, which schedules widget paints
    // separately. Mark reads stale immediately even in a frame: a Sharing
    // detail can rebuild before the account host after a confirmed change.
    if (ref.mounted) ref.invalidateSelf();
  }

  workspace.addListener(changed);
  ref.onDispose(() => workspace.removeListener(changed));
}
