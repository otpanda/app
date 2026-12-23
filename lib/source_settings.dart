import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'gmail_source.dart';
import 'offline_gate.dart';
import 'otp_notice.dart';
import 'read_workspace_controller.dart';
import 'settings_hub.dart';
import 'source_settings_presentation.dart';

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
  final _providers = ProviderContainer();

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
    _providers.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) {
        final workspace = controller;
        final bridge = workspace.bridge;
        final offline = widget.offline;
        final view = ref.watch(sourceSettingsPresentation(workspace));
        final sources = view.sources;
        final message = view.message;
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
                    key: ObjectKey(bridge),
                    bridge: bridge as GmailSourceBridge,
                    onOpenAccount: widget.onOpenAccount,
                    sourceStateKnown:
                        view.loaded && !view.loading && message.isEmpty,
                    hasGmailSource: sources.any((s) => s.kind == 'gmail'),
                    sourceStateCurrent: () =>
                        mounted &&
                        workspace == controller &&
                        !widget.offline &&
                        workspace.signedIn &&
                        workspace.sourcesLoaded &&
                        !workspace.sourcesLoading &&
                        workspace.sourcesMessage.isEmpty,
                  ),
              if (!view.loaded && (offline || message.isEmpty))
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
              if (view.loaded &&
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
                        key: ValueKey((bridge, source.id)),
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
    ),
  );
}
