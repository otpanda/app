import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../offline_totp/native_offline_workspace_runtime.dart';
import '../session_contract.dart';

/// A local view, never a fabricated server session. No management or network
/// action is exposed here. Shared cached codes retain their ordinary expiry.
class NativeOfflineWorkspacePage extends StatefulWidget {
  const NativeOfflineWorkspacePage({
    super.key,
    required this.runtime,
    required this.onReconnect,
    this.onRename,
    this.onPin,
    this.onTag,
    this.onAddKeys,
    this.importPage,
    this.clock,
  });

  /// Offline edits. Each returns false when the change cannot be kept offline.
  final bool Function(String entryId, String label)? onRename;
  final bool Function(String entryId, bool pinned)? onPin;
  final bool Function(String entryId, String tagId, bool on)? onTag;

  /// Adds keys from pasted links. Returns null on success, else a reason.
  final Future<String?> Function(String text)? onAddKeys;

  /// The import screen (file or scan), shown on its own page. Null hides it.
  final Widget Function(BuildContext context)? importPage;
  final NativeOfflineWorkspaceRuntime runtime;
  final VoidCallback onReconnect;
  final int Function()? clock;
  @override
  State<NativeOfflineWorkspacePage> createState() => _State();
}

class _State extends State<NativeOfflineWorkspacePage> {
  String query = '';
  Timer? _tick;
  int now() => widget.clock?.call() ?? DateTime.now().millisecondsSinceEpoch;
  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) unawaited(widget.runtime.refreshLocalCodes());
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Future<void> copy(ReceivedCode code) async {
    // Recheck against the current unlocked view and clock at the action, not
    // only when this tile was built. Lock, owner switch and expiry win.
    if (!code.active(now()) ||
        !widget.runtime.visibleCodes.any(
          (c) => c.entryId == code.entryId && c.value == code.value,
        )) {
      return;
    }
    await Clipboard.setData(ClipboardData(text: code.value));
  }

  void _refused() {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text("This can't be changed offline.")),
    );
  }

  Future<void> _tags(ManagedEntry entry) async {
    final org = widget.runtime.organization;
    final tags = [
      for (final t in (org?['tags'] as List? ?? const []))
        if (t is Map && t['id'] is String && t['label'] is String)
          (id: t['id'] as String, label: t['label'] as String),
    ];
    final on = <String>{
      for (final e in (org?['entries'] as List? ?? const []))
        if (e is Map && e['entryId'] == entry.id)
          for (final t in (e['tagIds'] as List? ?? const []))
            if (t is String) t,
    };
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('Tags'),
          content: tags.isEmpty
              ? const Text('No tags saved on this device yet.')
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final t in tags)
                      CheckboxListTile(
                        value: on.contains(t.id),
                        title: Text(t.label),
                        onChanged: (value) {
                          final next = value ?? false;
                          if (widget.onTag?.call(entry.id, t.id, next) ??
                              false) {
                            setState(
                              () => next ? on.add(t.id) : on.remove(t.id),
                            );
                          } else {
                            Navigator.of(context).pop();
                            _refused();
                          }
                        },
                      ),
                  ],
                ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Done'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _addKeys() async {
    final controller = TextEditingController();
    String? problem;
    final text = await showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('Add keys'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Paste one otpauth:// link per line. They work here at once '
                'and are saved to your account when you are back online.',
              ),
              TextField(
                controller: controller,
                autofocus: true,
                minLines: 2,
                maxLines: 6,
                decoration: InputDecoration(errorText: problem),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () async {
                final reason = await widget.onAddKeys?.call(controller.text);
                if (!context.mounted) return;
                if (reason == null) {
                  Navigator.of(context).pop(controller.text);
                } else {
                  setState(() => problem = reason);
                }
              },
              child: const Text('Add'),
            ),
          ],
        ),
      ),
    );
    controller.dispose();
    if (text != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Added. Not backed up yet.')),
      );
    }
  }

  Future<void> _rename(ManagedEntry entry) async {
    final controller = TextEditingController(text: entry.service);
    final label = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename'),
        content: TextField(controller: controller, autofocus: true),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (label == null || label.isEmpty || label == entry.service) return;
    if (!(widget.onRename?.call(entry.id, label) ?? false)) _refused();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.runtime,
    builder: (context, _) {
      final runtime = widget.runtime;
      final snapshot = runtime.snapshot;
      final codes = {for (final c in runtime.visibleCodes) c.entryId: c};
      final org = runtime.organization;
      final pinned = <String>{}, tagIdsByEntry = <String, List<String>>{};
      final tagLabels = <String, String>{};
      if (org != null) {
        for (final t in (org['tags'] as List? ?? const [])) {
          if (t is Map && t['id'] is String && t['label'] is String) {
            tagLabels[t['id'] as String] = t['label'] as String;
          }
        }
        for (final e in (org['entries'] as List? ?? const [])) {
          if (e is Map && e['entryId'] is String) {
            final id = e['entryId'] as String;
            if (e['pinned'] == true) pinned.add(id);
            tagIdsByEntry[id] = [
              for (final t in (e['tagIds'] as List? ?? const []))
                if (t is String && tagLabels.containsKey(t)) tagLabels[t]!,
            ];
          }
        }
      }
      final entries = snapshot?.entries
          .where(
            (e) => '${e.service} ${e.account}'.toLowerCase().contains(
              query.toLowerCase(),
            ),
          )
          .toList();
      // Pinned entries first, otherwise the saved order.
      if (entries != null) {
        final order = {
          for (var i = 0; i < entries.length; i++) entries[i].id: i,
        };
        entries.sort((a, b) {
          final pa = pinned.contains(a.id), pb = pinned.contains(b.id);
          if (pa != pb) return pa ? -1 : 1;
          return order[a.id]!.compareTo(order[b.id]!);
        });
      }
      final waiting = runtime.pendingChangeCount;
      final unsynced = runtime.pendingAddIds;
      return Scaffold(
        floatingActionButton: widget.onAddKeys == null
            ? null
            : FloatingActionButton.extended(
                onPressed: () => unawaited(_addKeys()),
                icon: const Icon(Icons.add),
                label: const Text('Add key'),
              ),
        appBar: AppBar(
          title: TextField(
            decoration: const InputDecoration(
              hintText: 'Search codes',
              prefixIcon: Icon(Icons.search),
              border: InputBorder.none,
            ),
            onChanged: (value) => setState(() => query = value),
          ),
          actions: [
            if (widget.importPage != null)
              IconButton(
                tooltip: 'Import keys',
                onPressed: () => unawaited(
                  Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (c) => Scaffold(
                        appBar: AppBar(title: const Text('Import keys')),
                        body: widget.importPage!(c),
                      ),
                    ),
                  ),
                ),
                icon: const Icon(Icons.upload_file),
              ),
            IconButton(
              tooltip: 'Reconnect',
              onPressed: widget.onReconnect,
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        body: snapshot == null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    runtime.phase == NativeOfflineWorkspacePhase.opening
                        ? 'Opening local codes...'
                        : runtime.phase == NativeOfflineWorkspacePhase.locked
                        ? 'Local codes are locked.'
                        : 'Local codes could not be opened. Your saved data has not been reset.',
                    textAlign: TextAlign.center,
                  ),
                ),
              )
            : Column(
                children: [
                  const Padding(
                    padding: EdgeInsets.fromLTRB(16, 8, 16, 12),
                    child: Row(
                      children: [
                        Icon(Icons.cloud_off_outlined, size: 18),
                        SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Offline. Your own saved authenticator codes still work.',
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (waiting > 0)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: Row(
                        children: [
                          const Icon(Icons.sync, size: 18),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              waiting == 1
                                  ? '1 change will sync when you are back online.'
                                  : '$waiting changes will sync when you are back online.',
                            ),
                          ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: entries!.isEmpty
                        ? Center(
                            child: Text(
                              query.isEmpty
                                  ? 'No saved codes yet.'
                                  : 'No matching codes.',
                            ),
                          )
                        : ListView.builder(
                            padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
                            itemCount: entries.length,
                            itemBuilder: (context, index) {
                              final entry = entries[index],
                                  code = codes[entries[index].id];
                              return Card(
                                child: ListTile(
                                  leading: Icon(
                                    entry.totp
                                        ? Icons.key_outlined
                                        : Icons.message_outlined,
                                  ),
                                  title: Row(
                                    children: [
                                      if (pinned.contains(entry.id))
                                        const Padding(
                                          padding: EdgeInsets.only(right: 6),
                                          child: Icon(Icons.push_pin, size: 16),
                                        ),
                                      Expanded(child: Text(entry.service)),
                                    ],
                                  ),
                                  subtitle: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      if (entry.account.isNotEmpty)
                                        Text(entry.account),
                                      if (unsynced.contains(entry.id))
                                        const Text('Not backed up yet'),
                                      if ((tagIdsByEntry[entry.id] ?? const [])
                                          .isNotEmpty)
                                        Text(
                                          tagIdsByEntry[entry.id]!.join(', '),
                                        ),
                                      Text(
                                        code?.value ??
                                            (entry.manage && entry.totp
                                                ? 'Local code unavailable'
                                                : 'Connect to refresh this code'),
                                        style: code == null
                                            ? null
                                            : Theme.of(context)
                                                  .textTheme
                                                  .headlineSmall,
                                      ),
                                    ],
                                  ),
                                  trailing: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (code != null)
                                        IconButton(
                                          tooltip: 'Copy code',
                                          onPressed: () => copy(code),
                                          icon: const Icon(Icons.copy_outlined),
                                        ),
                                      if (entry.manage &&
                                          (widget.onRename != null ||
                                              widget.onPin != null ||
                                              widget.onTag != null))
                                        PopupMenuButton<String>(
                                          tooltip: 'More',
                                          onSelected: (value) {
                                            if (value == 'rename') {
                                              unawaited(_rename(entry));
                                            } else if (value == 'tags') {
                                              unawaited(_tags(entry));
                                            } else if (!(widget.onPin?.call(
                                                  entry.id,
                                                  !pinned.contains(entry.id),
                                                ) ??
                                                false)) {
                                              _refused();
                                            }
                                          },
                                          itemBuilder: (context) => [
                                            const PopupMenuItem(
                                              value: 'rename',
                                              child: Text('Rename'),
                                            ),
                                            if (widget.onTag != null)
                                              const PopupMenuItem(
                                                value: 'tags',
                                                child: Text('Tags'),
                                              ),
                                            PopupMenuItem(
                                              value: 'pin',
                                              child: Text(
                                                pinned.contains(entry.id)
                                                    ? 'Unpin'
                                                    : 'Pin',
                                              ),
                                            ),
                                          ],
                                        ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
      );
    },
  );
}
