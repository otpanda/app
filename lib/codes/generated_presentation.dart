import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../read_workspace_controller.dart';
import '../session_contract.dart';
import '../totp_batch_contract.dart';
import 'workspace_presentation.dart';

/// Display-only values, never a proof or permission to copy a code.
final class GeneratedCodeTileView {
  const GeneratedCodeTileView({
    this.local,
    this.batch,
    this.localCopyAvailable = false,
    this.awaitingBoundary = false,
    this.expectedDigits,
  });

  final ReceivedCode? local;
  final BatchCode? batch;
  final bool localCopyAvailable, awaitingBoundary;
  final int? expectedDigits;

  @override
  String toString() => 'GeneratedCodeTileView(redacted)';
}

typedef GeneratedTilesView = Map<String, GeneratedCodeTileView>;

/// Receives presentation events from the existing period/batch producers, but
/// has no transport, timing, key access, clipboard or authorization authority.
final class GeneratedTilesSource extends ChangeNotifier {
  GeneratedTilesSource(this.read);
  final GeneratedTilesView Function(CodesWorkspaceView) read;
  void changed() => notifyListeners();
}

/// Local period completion and copy masking can change between two paints.
/// Invalidate this screen's projection synchronously without carrying proof or
/// clipboard authority. Parent widget replacement still has its own binding.
final codesGeneratedDisplayPulse =
    NotifierProvider<GeneratedDisplayPulse, Object>(GeneratedDisplayPulse.new);

final class GeneratedDisplayPulse extends Notifier<Object> {
  @override
  Object build() => Object();

  void changed() => state = Object();
}

typedef GeneratedTilesBinding = ({
  ReadWorkspaceController controller,
  GeneratedTilesSource source,
  // A new widget binding re-evaluates presentation guards in the same frame.
  Object screenBinding,
});

final codesGeneratedTiles = Provider.autoDispose
    .family<GeneratedTilesView, GeneratedTilesBinding>((ref, binding) {
      ref.watch(codesGeneratedDisplayPulse);
      final source = binding.source;
      var queued = false;
      void changed() {
        if (queued) return;
        queued = true;
        scheduleMicrotask(() {
          queued = false;
          if (ref.mounted) ref.invalidateSelf();
        });
      }

      source.addListener(changed);
      ref.onDispose(() => source.removeListener(changed));
      final workspace = ref.watch(codesWorkspace(binding.controller));
      if (workspace.phase != CodesWorkspacePhase.loaded ||
          workspace.data.ownerId == null) {
        return const {};
      }
      return Map.unmodifiable(source.read(workspace));
    });
