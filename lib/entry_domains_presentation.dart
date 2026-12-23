import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'entry_domains.dart';

typedef EntryDomainsView = ({
  List<String>? saved,
  List<String> current,
  bool loading,
  bool busy,
  bool changed,
  String error,
  String loadError,
});

extension EntryDomainsEdits on EntryDomainsView {
  bool get dirty => saved != null && !listEquals(saved, current);
  bool get editable => saved != null && !loading && !busy;
}

final entryDomainsPresentation =
    NotifierProvider<EntryDomainsPresentation, EntryDomainsView>(
      EntryDomainsPresentation.new,
    );

/// One editor's presentation. Only the route can ask the bridge to apply edits.
final class EntryDomainsPresentation extends Notifier<EntryDomainsView> {
  @override
  EntryDomainsView build() => (
    saved: null,
    current: const [],
    loading: true,
    busy: false,
    changed: false,
    error: '',
    loadError: '',
  );

  bool retry() {
    if (state.loading || state.busy || state.saved != null) return false;
    _update(loading: true, loadError: '');
    return true;
  }

  void loaded(List<String> hosts) {
    final snapshot = List<String>.unmodifiable(hosts);
    _update(saved: snapshot, current: snapshot, loading: false, loadError: '');
  }

  void failedRead() =>
      _update(loading: false, loadError: 'Could not load websites.');

  bool add(String text) {
    if (!state.editable) return false;
    final host = normalizeEntryDomain(text);
    final error = host == null
        ? 'Enter one exact website such as example.com.'
        : state.current.contains(host)
        ? '$host is already listed.'
        : state.current.length >= entryDomainsMax
        ? 'You can add up to $entryDomainsMax websites.'
        : null;
    if (error != null || host == null) {
      _update(error: error);
      return false;
    }
    _update(current: List.unmodifiable([...state.current, host]), error: '');
    return true;
  }

  void remove(String host) {
    if (state.editable) {
      _update(
        current: List.unmodifiable(state.current.where((d) => d != host)),
      );
    }
  }

  List<String>? startSave() {
    if (!state.editable || !state.dirty) return null;
    final snapshot = state.current;
    _update(busy: true, error: '');
    return snapshot;
  }

  void settleSave({required bool confirmed}) => _update(
    busy: false,
    changed: true,
    error: confirmed ? '' : 'Could not confirm the change. Close and reopen this editor to check whether it was saved.',
  );

  void _update({
    List<String>? saved,
    List<String>? current,
    bool? loading,
    bool? busy,
    bool? changed,
    String? error,
    String? loadError,
  }) => state = (
    saved: saved ?? state.saved,
    current: current ?? state.current,
    loading: loading ?? state.loading,
    busy: busy ?? state.busy,
    changed: changed ?? state.changed,
    error: error ?? state.error,
    loadError: loadError ?? state.loadError,
  );
}
