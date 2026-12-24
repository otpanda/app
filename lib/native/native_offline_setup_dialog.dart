import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../offline_totp/seed_sync_coordinator.dart';

enum NativeOfflineSetupResult {
  ready,
  emptyEnabled,
  cancelled,
  unconfirmed,
  tooLarge,
}

typedef NativeOfflineSetupWork = Future<NativeOfflineSetupResult> Function(
  SeedSyncTransfer transfer,
);

Future<NativeOfflineSetupResult?> showNativeOfflineSetupDialog(
  BuildContext context,
  NativeOfflineSetupWork run,
) => showDialog<NativeOfflineSetupResult>(
  context: context,
  barrierDismissible: false,
  builder: (context) => ProviderScope(child: _OfflineSetupDialog(run: run)),
);

typedef _SetupState = ({
  SeedSyncDownloadProgress? progress,
  NativeOfflineSetupResult? terminal,
});

class _SetupPresentation extends Notifier<_SetupState> {
  @override
  _SetupState build() => (progress: null, terminal: null);

  void update(SeedSyncDownloadProgress progress) {
    if (ref.mounted) state = (progress: progress, terminal: null);
  }

  void showResult(NativeOfflineSetupResult result) {
    if (ref.mounted) state = (progress: null, terminal: result);
  }
}

class _OfflineSetupDialog extends ConsumerStatefulWidget {
  const _OfflineSetupDialog({required this.run});
  final NativeOfflineSetupWork run;

  @override
  ConsumerState<_OfflineSetupDialog> createState() =>
      _OfflineSetupDialogState();
}

class _OfflineSetupDialogState extends ConsumerState<_OfflineSetupDialog> {
  final _state = NotifierProvider.autoDispose(_SetupPresentation.new);
  late final SeedSyncTransfer _transfer;

  @override
  void initState() {
    super.initState();
    _transfer = SeedSyncTransfer(
      onProgress: (progress) {
        if (mounted) ref.read(_state.notifier).update(progress);
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_run());
    });
  }

  Future<void> _run() async {
    if (_transfer.cancelled) return;
    var result = NativeOfflineSetupResult.unconfirmed;
    try {
      result = await widget.run(_transfer);
    } catch (_) {
      // A lost response is not proof that the write failed or succeeded.
    }
    if (!mounted || _transfer.cancelled) return;
    if (result == NativeOfflineSetupResult.unconfirmed ||
        result == NativeOfflineSetupResult.emptyEnabled ||
        result == NativeOfflineSetupResult.tooLarge) {
      ref.read(_state.notifier).showResult(result);
    } else {
      Navigator.of(context).pop(result);
    }
  }

  @override
  void dispose() {
    _transfer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(_state);
    final stage = state.progress?.stage;
    final received = state.progress?.received ?? 0;
    final total = state.progress?.total;
    final saving = stage == SeedSyncDownloadStage.saving;
    final receiving =
        stage == SeedSyncDownloadStage.downloading &&
        total != null &&
        total > 0;
    final terminal = state.terminal;
    final status = terminal == NativeOfflineSetupResult.emptyEnabled
        ? 'Offline setup is on. There are no authenticator codes to download yet.'
        : terminal == NativeOfflineSetupResult.tooLarge
        ? 'This setup needs more keys than the current download can handle. No new offline keys were saved.'
        : terminal == NativeOfflineSetupResult.unconfirmed
        ? "Couldn't confirm offline setup. Check the switch before trying again."
        : switch (stage) {
            SeedSyncDownloadStage.downloading when receiving =>
              'Downloaded $received of $total keys',
            SeedSyncDownloadStage.downloading =>
              'Checking the keys already on this device…',
            SeedSyncDownloadStage.saving =>
              'Saving and checking offline codes…',
            _ => 'Verifying this device and checking what it needs…',
          };
    return PopScope<NativeOfflineSetupResult>(
      canPop: false,
      child: AlertDialog(
        scrollable: true,
        title: const Text('Setting up offline codes'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(liveRegion: true, child: Text(status)),
            if (terminal == null) ...[
              const SizedBox(height: 16),
              LinearProgressIndicator(
                value: receiving ? (received / total).clamp(0.0, 1.0) : null,
                semanticsLabel: 'Offline setup progress',
              ),
            ],
          ],
        ),
        actions: [
          if (terminal != null)
            TextButton(
              onPressed: () => Navigator.of(context).pop(terminal),
              child: const Text('Close'),
            )
          else
            TextButton(
              onPressed: saving
                  ? null
                  : () {
                      if (_transfer.cancel()) {
                        Navigator.of(context)
                            .pop(NativeOfflineSetupResult.cancelled);
                      }
                    },
              child: const Text('Cancel'),
            ),
        ],
      ),
    );
  }
}
