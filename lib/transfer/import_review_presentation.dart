import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'import_review.dart';

typedef ImportReviewView = ({
  List<bool> included,
  bool busy,
  ImportSaveOutcome? result,
  String message,
});

extension ImportReviewViewControls on ImportReviewView {
  int get selectedCount => included.where((value) => value).length;

  bool get editable =>
      !busy &&
      (result == null ||
          result == ImportSaveOutcome.capacity ||
          result == ImportSaveOutcome.cancelled);

  bool canStart({required bool atomic, required bool recoverable}) =>
      !busy &&
      (result == ImportSaveOutcome.unknown
          ? recoverable
          : editable && selectedCount > 0 && (atomic || selectedCount == 1));
}

final importReviewPresentation =
    NotifierProvider<ImportReviewPresentation, ImportReviewView>(
      () => ImportReviewPresentation(const []),
    );

/// Holds review choices, never parsed accounts, credentials or savers.
final class ImportReviewPresentation extends Notifier<ImportReviewView> {
  ImportReviewPresentation(Iterable<bool> initial)
    : _initial = List.unmodifiable(initial);
  final List<bool> _initial;

  @override
  ImportReviewView build() =>
      (included: _initial, busy: false, result: null, message: '');

  void toggle(int index) {
    if (!state.editable || index < 0 || index >= state.included.length) return;
    final next = state.included.toList();
    next[index] = !next[index];
    state = (
      included: List.unmodifiable(next),
      busy: false,
      result: state.result,
      message: state.message,
    );
  }

  ImportReviewView? start({required bool atomic, required bool recoverable}) {
    final previous = state;
    if (!previous.canStart(atomic: atomic, recoverable: recoverable)) {
      return null;
    }
    state = (
      included: previous.included,
      busy: true,
      result: previous.result,
      message: '',
    );
    return previous;
  }

  void settling(ImportSaveOutcome result) => state = (
    included: state.included,
    busy: true,
    result: result,
    message: '',
  );

  void finish(ImportSaveOutcome result, String message) => state = (
    included: state.included,
    busy: false,
    result: result,
    message: message,
  );
}
