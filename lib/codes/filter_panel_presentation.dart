import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'interaction_presentation.dart';

/// One scroll surface's mobile filter-row visibility. A desktop layout shows
/// the row regardless of this value; scroll bookkeeping stays with the view.
final filterPanelRevealed = NotifierProvider<FilterPanel, bool>(
  FilterPanel.new,
);

final class FilterPanel extends Notifier<bool> {
  @override
  bool build() => false;

  void show(bool revealed) => state = revealed;
}

/// Observes the opening Codes workspace, without borrowing its container as a
/// parent scope. The Navigator can outlive the Codes widget and its container.
final class CodesFilterSession {
  CodesFilterSession(this._source) {
    _interaction = _source.read(codesInteraction.notifier);
    _active = _interaction.capture();
  }

  final ProviderContainer _source;
  late final CodesInteraction _interaction;
  late final bool Function() _active;

  Set<String>? get selection =>
      _active() ? _source.read(codesInteraction).filters : null;

  void choose(String id, bool enabled) {
    final selected = selection;
    if (selected == null) return;
    final next = {...selected};
    if (enabled) {
      next.add(id);
    } else {
      next.remove(id);
    }
    _interaction.filter(next);
  }

  void clear() {
    if (_active()) _interaction.filter(const {});
  }

  void Function() observe(void Function() changed) {
    if (!_active()) return () {};
    final subscription = _source.listen(
      codesInteraction.select((view) => view.filters),
      (_, _) => changed(),
    );
    final stop = _interaction.onRetired(changed);
    return () {
      stop();
      subscription.close();
    };
  }
}

/// A read-only live projection; the dialog has no separate chosen set.
final overflowFilterSelection = Provider.autoDispose
    .family<Set<String>?, CodesFilterSession>((ref, session) {
      final stop = session.observe(() {
        scheduleMicrotask(() {
          if (ref.mounted) ref.invalidateSelf();
        });
      });
      ref.onDispose(stop);
      return session.selection;
    });
