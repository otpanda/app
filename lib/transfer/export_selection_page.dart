import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../otp_notice.dart';

import 'package:material_ui/material_ui.dart';

import '../content_width.dart';

import 'export_entry.dart';
import 'export_pages.dart';
import 'export_routes.dart';
import 'export_selection_presentation.dart';

export 'export_selection_presentation.dart' show ExportCandidate;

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
  final _providers = ProviderContainer();
  final _search = TextEditingController();
  ExportSelectionPresentation get _view =>
      _providers.read(exportSelectionPresentation.notifier);

  @override
  void initState() {
    super.initState();
    scheduleMicrotask(load);
  }

  @override
  void dispose() {
    _search.dispose();
    _providers.dispose();
    super.dispose();
  }

  Future<void> load() async {
    if (!mounted || !_view.beginLoad()) return;
    try {
      final list = await widget.loadCandidates();
      if (mounted) _view.load(list);
    } catch (_) {
      if (mounted) _view.fail();
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _buildExport(context, ref.watch(exportSelectionPresentation)),
    ),
  );

  Widget _buildExport(BuildContext context, ExportSelectionView view) {
    final ids = view.exporting;
    if (view.phase == ExportSelectionPhase.exporting) {
      // One back arrow, owned by the export page: it goes back one step, to
      // the format tiles' previous step, which is this account selection.
      return ExportCodesPage(
        key: ValueKey(view.run),
        entries: widget.makeSource(ids),
        saveFile: widget.saveFile,
        saveFileLive: widget.saveFileLive,
        newUuid: widget.newUuid,
        savedText: widget.savedText,
        saveFailureText: widget.saveFailureText,
        onBack: () {
          if (mounted) _view.back(view.run);
        },
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Choose accounts')),
      body: ContentWidth(child: _selection(context, view)),
    );
  }

  Widget _selection(BuildContext context, ExportSelectionView view) {
    final list = view.catalogue;
    if (view.phase == ExportSelectionPhase.failed) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: OtpNotice(
                message: 'Could not load your accounts.',
                dismiss: OtpNoticeDismiss.manual,
              ),
            ),
            TextButton(onPressed: load, child: const Text('Try again')),
          ],
        ),
      );
    }
    if (view.phase != ExportSelectionPhase.choosing) {
      return const Center(child: CircularProgressIndicator());
    }
    if (list.isEmpty) {
      return const Center(child: Text('There are no accounts to export.'));
    }
    final cap = view.capacity;
    final over = cap < list.length;
    final rows = view.shown;
    final selected = view.selected;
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
                controller: _search,
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search),
                  labelText: 'Search accounts',
                ),
                onChanged: (v) {
                  if (mounted) _view.search(v);
                },
              ),
              Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  TextButton(
                    key: const Key('export-select-shown'),
                    onPressed: rows.isEmpty
                        ? null
                        : () {
                            if (mounted) _view.selectShown();
                          },
                    child: Text(
                      view.query.trim().isEmpty ? 'Select all' : 'Select shown',
                    ),
                  ),
                  TextButton(
                    key: const Key('export-clear'),
                    onPressed: selected.isEmpty
                        ? null
                        : () {
                            if (mounted) _view.clear();
                          },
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
              final blocked = !on && !view.canAdd(c.entryId);
              return CheckboxListTile(
                key: ValueKey('export-row-${c.entryId}'),
                value: on,
                onChanged: blocked
                    ? null
                    : (v) {
                        if (mounted) _view.toggle(c.entryId, v == true);
                      },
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
              onPressed: view.fits
                  ? () {
                      if (mounted) _view.chooseExport();
                    }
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
}
