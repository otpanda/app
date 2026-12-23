import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'export_routes.dart';

/// Export catalogue metadata only: no secret, seed, or code.
final class ExportCandidate {
  const ExportCandidate({
    required this.entryId,
    required this.title,
    this.subtitle = '',
  });
  final String entryId, title, subtitle;
}

enum ExportSelectionPhase { initial, loading, failed, choosing, exporting }

typedef ExportSelectionView = ({
  ExportSelectionPhase phase,
  List<ExportCandidate> catalogue,
  Set<String> selected,
  String query,
  List<String> exporting,
  int run,
});

extension ExportSelectionCatalogue on ExportSelectionView {
  int get capacity => exportSelectionCapacity(catalogue.map((c) => c.entryId));
  bool get fits =>
      selected.isNotEmpty &&
      exportSelectionCapacity(selected) == selected.length;

  bool canAdd(String id) =>
      exportSelectionCapacity([...selected, id]) > selected.length;

  List<ExportCandidate> get shown {
    final term = query.trim().toLowerCase();
    return [
      for (final row in catalogue)
        if (term.isEmpty ||
            row.title.toLowerCase().contains(term) ||
            row.subtitle.toLowerCase().contains(term))
          row,
    ];
  }
}

final exportSelectionPresentation =
    NotifierProvider<ExportSelectionPresentation, ExportSelectionView>(
      ExportSelectionPresentation.new,
    );

/// One export catalogue's selection UI. Source creation, verification and any
/// export or file operation remain outside this provider.
final class ExportSelectionPresentation extends Notifier<ExportSelectionView> {
  @override
  ExportSelectionView build() => (
    phase: ExportSelectionPhase.initial,
    catalogue: const [],
    selected: const {},
    query: '',
    exporting: const [],
    run: 0,
  );

  bool beginLoad() {
    if (state.phase != ExportSelectionPhase.initial &&
        state.phase != ExportSelectionPhase.failed) {
      return false;
    }
    _update(phase: ExportSelectionPhase.loading);
    return true;
  }

  void fail() => _update(phase: ExportSelectionPhase.failed);

  void load(Iterable<ExportCandidate> catalogue) {
    final seen = <String>{};
    final unique = [
      for (final row in catalogue)
        if (seen.add(row.entryId)) row,
    ];
    _update(
      phase: ExportSelectionPhase.choosing,
      catalogue: List.unmodifiable(unique),
      selected: exportSelectionCapacity(seen) == unique.length
          ? Set.unmodifiable(seen)
          : const {},
    );
  }

  bool get _choosing => state.phase == ExportSelectionPhase.choosing;

  void search(String query) {
    if (_choosing) _update(query: query);
  }

  void clear() {
    if (_choosing) _update(selected: const {});
  }

  void toggle(String id, bool on) {
    if (!_choosing || !state.catalogue.any((row) => row.entryId == id)) return;
    final next = {...state.selected};
    if (on) {
      if (!next.contains(id) && state.canAdd(id)) next.add(id);
    } else {
      next.remove(id);
    }
    _update(selected: Set.unmodifiable(next));
  }

  void selectShown() {
    if (!_choosing) return;
    final next = {...state.selected};
    final ids = state.shown
        .map((row) => row.entryId)
        .where((id) => !next.contains(id));
    // Fill a prefix of the current result list within the same request budget.
    final room = exportSelectionCapacity([...next, ...ids]) - next.length;
    next.addAll(ids.take(room));
    _update(selected: Set.unmodifiable(next));
  }

  void chooseExport() {
    if (!_choosing || !state.fits) return;
    _update(
      phase: ExportSelectionPhase.exporting,
      exporting: List.unmodifiable([...state.selected]..sort()),
    );
  }

  void back(int run) {
    if (state.phase != ExportSelectionPhase.exporting || state.run != run) {
      return;
    }
    _update(
      phase: ExportSelectionPhase.choosing,
      exporting: const [],
      run: run + 1,
    );
  }

  void _update({
    ExportSelectionPhase? phase,
    List<ExportCandidate>? catalogue,
    Set<String>? selected,
    String? query,
    List<String>? exporting,
    int? run,
  }) => state = (
    phase: phase ?? state.phase,
    catalogue: catalogue ?? state.catalogue,
    selected: selected ?? state.selected,
    query: query ?? state.query,
    exporting: exporting ?? state.exporting,
    run: run ?? state.run,
  );
}
