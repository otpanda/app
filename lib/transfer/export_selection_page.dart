import '../otp_notice.dart';
import 'package:material_ui/material_ui.dart';
import '../content_width.dart';

import 'export_entry.dart';
import 'export_pages.dart';
import 'export_routes.dart';

/// Metadata only: no secret, no seed, no code. [entryId] is the stable server
/// id the export asks for. [title] and [subtitle] are display text.
final class ExportCandidate {
  const ExportCandidate({
    required this.entryId,
    required this.title,
    this.subtitle = '',
  });
  final String entryId, title, subtitle;
}

/// Builds the export source for exactly these ids (sorted or not, unique).
typedef ExportSourceFactory = ExportEntrySource Function(List<String> ids);

/// Choose which accounts to export, then reauth and export them. One export
/// holds up to [exportMaxEntries] accounts (and fewer if their ids make the
/// request too large), so with more accounts than that the owner picks a
/// subset and exports again for the rest. Nothing is selected for a list that
/// does not fit; a list that fits starts fully selected.
class ExportSelectionPage extends StatefulWidget {
  const ExportSelectionPage({
    super.key,
    required this.loadCandidates,
    required this.makeSource,
    this.saveFile,
    this.saveFileLive,
    this.newUuid,
    this.savedText = 'File saved.',
    this.saveFailureText = 'Not saved.',
  });
  final Future<List<ExportCandidate>> Function() loadCandidates;
  final ExportSourceFactory makeSource;
  final ExportFileSaver? saveFile;
  final ExportFileSaverLive? saveFileLive;
  final String Function()? newUuid;
  final String savedText;
  final String saveFailureText;
  @override
  State<ExportSelectionPage> createState() => _ExportSelectionState();
}

class _ExportSelectionState extends State<ExportSelectionPage> {
  List<ExportCandidate>? all;
  bool failed = false;
  final selected = <String>{};
  String query = '';
  List<String>? exporting;
  int run = 0;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    setState(() => failed = false);
    try {
      final list = await widget.loadCandidates();
      final seen = <String>{};
      final unique = [
        for (final c in list)
          if (seen.add(c.entryId)) c,
      ];
      if (!mounted) return;
      setState(() {
        all = unique;
        selected.clear();
        if (exportSelectionCapacity(unique.map((c) => c.entryId)) ==
            unique.length) {
          selected.addAll(unique.map((c) => c.entryId));
        }
      });
    } catch (_) {
      if (mounted) setState(() => failed = true);
    }
  }

  List<ExportCandidate> get shown {
    final q = query.trim().toLowerCase();
    return [
      for (final c in all ?? const <ExportCandidate>[])
        if (q.isEmpty ||
            c.title.toLowerCase().contains(q) ||
            c.subtitle.toLowerCase().contains(q))
          c,
    ];
  }

  int get limit => exportSelectionCapacity(selected);
  bool get fits => selected.isNotEmpty && limit == selected.length;

  void toggle(String id, bool on) {
    setState(() {
      if (on) {
        selected.add(id);
      } else {
        selected.remove(id);
      }
    });
  }

  /// Selects the shown accounts, but never more than one export can carry.
  void selectShown() {
    setState(() {
      final ids = shown.map((c) => c.entryId).toList();
      final room =
          exportSelectionCapacity([...selected, ...ids]) - selected.length;
      var added = 0;
      for (final id in ids) {
        if (selected.contains(id)) continue;
        if (added >= room) break;
        selected.add(id);
        added++;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final ids = exporting;
    if (ids != null) {
      // One back arrow, owned by the export page: it goes back one step, to
      // the format tiles' previous step, which is this account selection.
      return ExportCodesPage(
        key: ValueKey(run),
        entries: widget.makeSource(ids),
        saveFile: widget.saveFile,
        saveFileLive: widget.saveFileLive,
        newUuid: widget.newUuid,
        savedText: widget.savedText,
        saveFailureText: widget.saveFailureText,
        onBack: () => setState(() {
          exporting = null;
          ++run;
        }),
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Choose accounts')),
      body: ContentWidth(child: _selection(context)),
    );
  }

  Widget _selection(BuildContext context) {
    final list = all;
    if (failed) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: OtpNotice(message: 'Could not load your accounts.', dismiss: OtpNoticeDismiss.persistent),
            ),
            TextButton(onPressed: load, child: const Text('Try again')),
          ],
        ),
      );
    }
    if (list == null) return const Center(child: CircularProgressIndicator());
    if (list.isEmpty) {
      return const Center(child: Text('There are no accounts to export.'));
    }
    final cap = exportSelectionCapacity(list.map((c) => c.entryId));
    final over = cap < list.length;
    final rows = shown;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                over
                    ? 'You have ${list.length} accounts. One export holds up to $cap, so choose up to $cap and export again for the rest.'
                    : 'Choose from your exportable authenticator accounts. Shared-in accounts are not included.',
              ),
              const SizedBox(height: 8),
              TextField(
                key: const Key('export-search'),
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search),
                  labelText: 'Search accounts',
                ),
                onChanged: (v) => setState(() => query = v),
              ),
              Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  TextButton(
                    key: const Key('export-select-shown'),
                    onPressed: rows.isEmpty ? null : selectShown,
                    child: Text(
                      query.trim().isEmpty ? 'Select all' : 'Select shown',
                    ),
                  ),
                  TextButton(
                    key: const Key('export-clear'),
                    onPressed: selected.isEmpty
                        ? null
                        : () => setState(selected.clear),
                    child: const Text('Clear'),
                  ),
                  Text(
                    '${selected.length} selected',
                    key: const Key('export-count'),
                  ),
                ],
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            itemCount: rows.length,
            itemBuilder: (context, i) {
              final c = rows[i];
              final on = selected.contains(c.entryId);
              final blocked = !on && selected.length >= limit && !_canAdd(c);
              return CheckboxListTile(
                key: ValueKey('export-row-${c.entryId}'),
                value: on,
                onChanged: blocked ? null : (v) => toggle(c.entryId, v == true),
                title: Text(c.title),
                subtitle: c.subtitle.isEmpty ? null : Text(c.subtitle),
              );
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton(
              key: const Key('export-continue'),
              onPressed: fits
                  ? () => setState(() => exporting = selected.toList()..sort())
                  : null,
              child: Text(
                selected.isEmpty
                    ? 'Choose accounts'
                    : 'Continue with ${selected.length}',
              ),
            ),
          ),
        ),
      ],
    );
  }

  bool _canAdd(ExportCandidate c) =>
      exportSelectionCapacity([...selected, c.entryId]) > selected.length;
}
