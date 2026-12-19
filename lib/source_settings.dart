import 'package:material_ui/material_ui.dart';

import 'gmail_source.dart';
import 'offline_gate.dart';
import 'otp_notice.dart';
import 'read_workspace_controller.dart';
import 'settings_hub.dart';

class SourceSettings extends StatefulWidget {
  const SourceSettings({
    super.key,
    required this.controller,
    this.offline = false,
    this.onOpenAccount,
  });
  final ReadWorkspaceController controller;
  final bool offline;
  final VoidCallback? onOpenAccount;
  @override
  State<SourceSettings> createState() => _SourceSettingsState();
}

class _SourceSettingsState extends State<SourceSettings>
    with WidgetsBindingObserver {
  ReadWorkspaceController get controller => widget.controller;
  bool _foreground = true;

  void _scheduleRead() {
    // showSources notifies the parent. Do not call it during a rebuild.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _foreground && !widget.offline) controller.showSources();
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground = state == null || state == AppLifecycleState.resumed;
    _scheduleRead();
  }

  @override
  void didUpdateWidget(SourceSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    final swapped = oldWidget.controller != controller;
    if (swapped || (!oldWidget.offline && widget.offline)) {
      oldWidget.controller.hideSources();
    }
    if (swapped || (oldWidget.offline && !widget.offline)) _scheduleRead();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground && !widget.offline) {
      controller.showSources();
    } else {
      controller.hideSources();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    controller.hideSources();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: controller,
    builder: (context, _) {
      final bridge = controller.bridge;
      final offline = widget.offline;
      final sources = controller.settingsSources;
      final message = controller.sourcesMessage;
      return OfflineGate(
        offline: offline,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (bridge is GmailSourceBridge)
              if (offline)
                // No Gmail status read or return-marker handling while offline.
                settingsCard('Gmail', const [
                  FilledButton(onPressed: null, child: Text('Connect Gmail')),
                ])
              else
                GmailSourceConnect(
                  bridge: bridge as GmailSourceBridge,
                  onOpenAccount: widget.onOpenAccount,
                  sourceStateKnown:
                      controller.sourcesLoaded &&
                      !controller.sourcesLoading &&
                      message.isEmpty,
                  hasGmailSource: sources.any((s) => s.kind == 'gmail'),
                ),
            if (!controller.sourcesLoaded && (offline || message.isEmpty))
              settingsCard('Sources', [
                if (offline)
                  const Text('Source list not yet loaded.')
                else ...[
                  Semantics(
                    label: 'Loading sources',
                    child: RedactedText('Connected source'),
                  ),
                  SizedBox(height: 8),
                  RedactedText('Connected mailboxes'),
                ],
              ]),
            if (!offline && message.isNotEmpty)
              settingsCard('Sources', [
                OtpNotice(message: message, dismiss: OtpNoticeDismiss.manual),
              ]),
            if (controller.sourcesLoaded &&
                (offline || message.isEmpty) &&
                sources.isEmpty)
              settingsCard('Sources', [
                Text(
                  offline
                      ? 'No sources in the last check.'
                      : 'No sources connected.',
                ),
              ]),
            for (final source in sources)
              settingsCard(source.label, [
                Text(source.kind.toUpperCase()),
                if (source.kind == 'gmail' && bridge is GmailSourceBridge)
                  if (offline)
                    const TextButton(
                      onPressed: null,
                      child: Text('Disconnect Gmail'),
                    )
                  else
                    GmailSourceDisconnect(
                      bridge: bridge as GmailSourceBridge,
                      sourceId: source.id,
                      label: source.label,
                      onChanged: () => controller.refreshSources(),
                    ),
              ]),
          ],
        ),
      );
    },
  );
}
