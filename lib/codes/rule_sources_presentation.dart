import 'package:flutter_riverpod/flutter_riverpod.dart';

typedef RuleSourcesView = ({
  List<Map<String, dynamic>>? rows,
  String error,
  bool busy,
});

final ruleSourcesPresentation =
    NotifierProvider<RuleSourcesPresentation, RuleSourcesView>(
      RuleSourcesPresentation.new,
    );

/// A per-Details view. Commands and the selected entry are bound separately.
final class RuleSourcesPresentation extends Notifier<RuleSourcesView> {
  @override
  RuleSourcesView build() => (rows: null, error: '', busy: false);

  void reset() => state = (rows: null, error: '', busy: false);

  void loaded(List<Map<String, dynamic>> rows, {required bool partial}) =>
      state = (
        rows: List.unmodifiable(rows.map(Map<String, dynamic>.unmodifiable)),
        error: partial
            ? 'More rules exist. Reloading a complete list is required before bulk changes.'
            : '',
        busy: state.busy,
      );

  void failed(String error) =>
      state = (rows: state.rows, error: error, busy: state.busy);

  bool begin() {
    if (state.busy) return false;
    state = (rows: state.rows, error: state.error, busy: true);
    return true;
  }

  void finish() => state = (rows: state.rows, error: state.error, busy: false);
}
