import 'adaptive_panel.dart';
import 'otp_notice.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'app_theme.dart';

import 'browser_session_contract.dart';
import 'entry_domains_presentation.dart';
import 'session_contract.dart';

/// The viewer's own extra websites for one entry (owned or shared with them).
/// Reads the current list first and offers editing only once it is loaded, so
/// a failed read can never be followed by a replace that wipes the list.
/// Pops true when a replace may have been applied, so the caller can reload.
class EntryDomainsDialog extends StatelessWidget {
  final EntryDomainsBridge bridge;
  final ManagedEntry entry;
  const EntryDomainsDialog({
    super.key,
    required this.bridge,
    required this.entry,
  });
  @override
  Widget build(BuildContext context) => _EntryDomainsEditor(
    key: ValueKey((bridge, entry.id)),
    bridge: bridge,
    entry: entry,
  );
}

class _EntryDomainsEditor extends StatefulWidget {
  const _EntryDomainsEditor({
    super.key,
    required this.bridge,
    required this.entry,
  });
  final EntryDomainsBridge bridge;
  final ManagedEntry entry;
  @override
  State<_EntryDomainsEditor> createState() => _EntryDomainsDialogState();
}

class _EntryDomainsDialogState extends State<_EntryDomainsEditor> {
  final input = TextEditingController();
  final _providers = ProviderContainer();
  EntryDomainsPresentation get _view =>
      _providers.read(entryDomainsPresentation.notifier);

  @override
  void initState() {
    super.initState();
    // Give the route a first loading frame even if the bridge fails immediately.
    Future<void>.microtask(() {
      if (mounted) return load();
    });
  }

  @override
  void dispose() {
    _providers.dispose();
    input.dispose();
    super.dispose();
  }

  Future<void> load() async {
    try {
      final all = await widget.bridge.readEntryDomains();
      if (mounted) _view.loaded(all[widget.entry.id] ?? const []);
    } catch (_) {
      if (mounted) _view.failedRead();
    }
  }

  void retry() {
    if (mounted && _view.retry()) load();
  }

  void add() {
    if (mounted && _view.add(input.text)) input.clear();
  }

  void close() {
    if (!mounted) return;
    final view = _providers.read(entryDomainsPresentation);
    if (!view.busy) Navigator.pop(context, view.changed);
  }

  Future<void> save() async {
    if (!mounted) return;
    final list = _view.startSave();
    if (list == null) return;
    try {
      await widget.bridge.replaceEntryDomains(widget.entry.id, list);
    } catch (_) {
      // The server may or may not have applied it. Preserve this on exit.
      if (mounted) _view.settleSave(confirmed: false);
      return;
    }
    if (mounted) {
      _view.settleSave(confirmed: true);
      Navigator.pop(context, true);
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _buildPanel(context, ref.watch(entryDomainsPresentation)),
    ),
  );

  Widget _buildPanel(BuildContext context, EntryDomainsView view) =>
      AdaptivePanel(
        key: const Key('entry-domains'),
        title: 'Websites for ${widget.entry.service}',
        onClose: view.busy ? null : close,
        actions: [
          TextButton(
            onPressed: view.busy ? null : close,
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            key: const Key('domains-save'),
            onPressed: view.busy || !view.dirty ? null : save,
            icon: const Icon(Icons.check),
            label: const Text('Save'),
          ),
        ],
        child: view.loading
            ? const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()),
              )
            : view.saved == null
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  OtpNotice(
                    message: view.loadError,
                    key: const Key('domains-load-error'),
                    dismiss: OtpNoticeDismiss.manual,
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton(
                    key: const Key('domains-retry'),
                    onPressed: retry,
                    child: const Text('Try again'),
                  ),
                ],
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Codes for this entry fill only on exactly these websites. '
                    'A subdomain or parent domain is not included unless you '
                    'add it. Only you see this list.',
                    style: TextStyle(fontSize: 12),
                  ),
                  const SizedBox(height: 8),
                  if (view.current.isEmpty)
                    const Text('No websites yet.', key: Key('domains-empty')),
                  for (final d in view.current)
                    Row(
                      children: [
                        Expanded(child: Text(d)),
                        IconButton(
                          key: Key('domain-remove-$d'),
                          tooltip: 'Remove $d',
                          onPressed: view.busy
                              ? null
                              : () {
                                  if (mounted) _view.remove(d);
                                },
                          icon: const Icon(Icons.close, size: 18),
                        ),
                      ],
                    ),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const Key('domain-input'),
                          controller: input,
                          enabled: !view.busy,
                          keyboardType: TextInputType.url,
                          autocorrect: false,
                          onSubmitted: (_) => add(),
                          decoration: const InputDecoration(
                            labelText: 'Website',
                            hintText: 'example.com',
                          ),
                        ),
                      ),
                      IconButton(
                        key: const Key('domain-add'),
                        tooltip: 'Add website',
                        onPressed: view.busy ? null : add,
                        icon: const Icon(Icons.add),
                      ),
                    ],
                  ),
                  ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 40),
                    child: view.error.isEmpty
                        ? const SizedBox.shrink()
                        : Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: Text(
                              view.error,
                              key: const Key('domains-error'),
                              style: TextStyle(color: context.pal.danger),
                            ),
                          ),
                  ),
                ],
              ),
      );
}
