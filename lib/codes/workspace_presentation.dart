import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../organization_contract.dart';
import '../read_workspace_controller.dart';
import '../session_contract.dart';
import '../unassigned_context.dart';

enum CodesWorkspacePhase {
  loading,
  loaded,
  cleared,
  failed,
  rateLimited,
  signedOut,
}

/// The displayed Codes workspace follows the borrowed controller but does not
/// own its transport, command authority, persistence or lifecycle.
typedef CodesWorkspaceView = ({
  CodesWorkspacePhase phase,
  CodeStoreView data,
  List<UnassignedContext> contexts,
  bool mutationUpdating,
  bool connectionLost,
  bool offlineView,
});

final codesWorkspace = Provider.autoDispose
    .family<CodesWorkspaceView, ReadWorkspaceController>((ref, controller) {
      _observeOutsideBuild(ref, (changed) {
        controller.addListener(changed);
        return () => controller.removeListener(changed);
      }, deferOnlyInFrame: true);
      final signedIn = controller.signedIn;
      return (
        phase: !signedIn
            ? CodesWorkspacePhase.signedOut
            : controller.hasLoaded
            ? CodesWorkspacePhase.loaded
            : controller.loading
            ? CodesWorkspacePhase.loading
            : controller.message.isNotEmpty
            ? (controller.rateLimited
                  ? CodesWorkspacePhase.rateLimited
                  : CodesWorkspacePhase.failed)
            : CodesWorkspacePhase.cleared,
        data: signedIn ? controller.store.view() : const CodeStoreView.empty(),
        contexts: signedIn ? List.unmodifiable(controller.contexts) : const [],
        mutationUpdating: controller.mutationUpdating,
        connectionLost: controller.connectionLost,
        offlineView: controller.offlineView,
      );
    });

/// Borrowed organization store; observers never own or issue pin/tag writes.
final codesOrganization = Provider.autoDispose
    .family<OrganizationView?, OrganizationStore?>((ref, store) {
      if (store == null) return null;
      _observeOutsideBuild(ref, store.listenToPresentation);
      return store.view();
    });

/// A source can retire during an ancestor's widget update, while its other
/// subscriber lives in a separate overlay. Notify only after that synchronous
/// stack unwinds; this does not defer retirement or command validation.
void _observeOutsideBuild(
  Ref ref,
  void Function() Function(void Function()) listen, {
  bool deferOnlyInFrame = false,
}) {
  var queued = false;
  final stop = listen(() {
    if (deferOnlyInFrame &&
        SchedulerBinding.instance.schedulerPhase !=
            SchedulerPhase.persistentCallbacks) {
      // An ordinary event is immediately visible to callers reading the
      // projection, including the signed-out or expired view.
      if (ref.mounted) ref.invalidateSelf();
      return;
    }
    if (queued) return;
    queued = true;
    scheduleMicrotask(() {
      queued = false;
      if (ref.mounted) ref.invalidateSelf();
    });
  });
  ref.onDispose(stop);
}
