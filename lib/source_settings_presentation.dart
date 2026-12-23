import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'read_workspace_controller.dart';
import 'session_contract.dart';

typedef SourceSettingsView = ({
  List<PrivateSource> sources,
  bool loaded,
  bool loading,
  String message,
});

/// Observes the existing owner-scoped source read. The workspace still owns
/// admission, transport, readback, backoff and snapshot retention.
final sourceSettingsPresentation = Provider.autoDispose
    .family<SourceSettingsView, ReadWorkspaceController>((ref, controller) {
      var queued = false;
      void changed() {
        if (SchedulerBinding.instance.schedulerPhase !=
            SchedulerPhase.persistentCallbacks) {
          if (ref.mounted) ref.invalidateSelf();
          return;
        }
        if (queued) return;
        queued = true;
        scheduleMicrotask(() {
          queued = false;
          if (ref.mounted) ref.invalidateSelf();
        });
      }

      controller.addListener(changed);
      ref.onDispose(() => controller.removeListener(changed));
      return (
        sources: List.unmodifiable(controller.settingsSources),
        loaded: controller.sourcesLoaded,
        loading: controller.sourcesLoading,
        message: controller.sourcesMessage,
      );
    });
