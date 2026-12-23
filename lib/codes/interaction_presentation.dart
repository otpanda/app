import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../account_sort.dart';

/// Per Codes surface. Text editing and focus stay with the widget; its search,
/// filters, selected accounts, sort inputs and copy feedback have one owner.
typedef CodesCopyFeedback = ({bool showTutorial, String? copiedTile});
typedef CodesInteractionView = ({
  String query,
  AccountSort sort,
  Set<String> filters,
  Set<String> selectedAccounts,
  Map<String, int> localLastUsed,
  CodesCopyFeedback copy,
  bool removalBusy,
});

final codesInteraction =
    NotifierProvider<CodesInteraction, CodesInteractionView>(
      CodesInteraction.new,
    );

final class CodesInteraction extends Notifier<CodesInteractionView> {
  Object? _scope;
  String? _owner;
  Object _generation = Object();
  final _retired = <void Function()>{};
  Timer? _copyTimer;
  bool _tutorialDismissed = false;

  @override
  CodesInteractionView build() {
    ref.onDispose(() {
      _copyTimer?.cancel();
      _retire();
    });
    return (
      query: '',
      sort: AccountSort.frequentlyUsed,
      filters: const {},
      selectedAccounts: const {},
      localLastUsed: const {},
      copy: (showTutorial: false, copiedTile: null),
      removalBusy: false,
    );
  }

  /// A hidden surface or old command must not reuse selection and ranking
  /// against a replacement controller, even if the account identifier matches.
  bool bind(Object scope, String? owner) {
    if (identical(_scope, scope) && _owner == owner) return false;
    _scope = scope;
    _owner = owner;
    _retire();
    _copyTimer?.cancel();
    final hadSearch = state.query.isNotEmpty;
    state = (
      query: '',
      sort: state.sort,
      filters: const {},
      selectedAccounts: const {},
      localLastUsed: const {},
      copy: (showTutorial: state.copy.showTutorial, copiedTile: null),
      removalBusy: false,
    );
    return hadSearch;
  }

  /// Used by asynchronous screen feedback; never grants copy or data access.
  bool Function() capture() {
    final generation = _generation;
    return () => identical(_generation, generation);
  }

  void _retire() {
    _generation = Object();
    final listeners = _retired.toList();
    _retired.clear();
    for (final listener in listeners) {
      listener();
    }
  }

  void Function() onRetired(void Function() listener) {
    _retired.add(listener);
    return () => _retired.remove(listener);
  }

  void search(String query) => _update(query: query);
  void sort(AccountSort sort) => _update(sort: sort);
  void filter(Set<String> filters) =>
      _update(filters: Set.unmodifiable(filters));

  void toggle(String entryId) {
    final next = state.selectedAccounts.toSet();
    if (!next.remove(entryId)) next.add(entryId);
    _update(selection: Set.unmodifiable(next));
  }

  void remove(String entryId) {
    if (state.selectedAccounts.contains(entryId)) {
      _update(
        selection: Set.unmodifiable(
          state.selectedAccounts.toSet()..remove(entryId),
        ),
      );
    }
  }

  void clearSelection() => _update(selection: const {});

  void used(String entryId, int time) =>
      _update(used: Map.unmodifiable({...state.localLastUsed, entryId: time}));

  /// The preference is device-wide, not tied to the current owner. A late
  /// read cannot undo a dismissal or a completed copy in this surface.
  void copyPreferenceLoaded({required bool seen}) {
    if (_tutorialDismissed) return;
    _update(copy: (showTutorial: !seen, copiedTile: state.copy.copiedTile));
  }

  void dismissCopyTutorial() {
    _tutorialDismissed = true;
    _update(copy: (showTutorial: false, copiedTile: state.copy.copiedTile));
  }

  /// Only called after a successful, still-scoped clipboard command.
  void copied(String tile) {
    _tutorialDismissed = true;
    _copyTimer?.cancel();
    _update(copy: (showTutorial: false, copiedTile: tile));
    _copyTimer = Timer(const Duration(milliseconds: 1400), () {
      _update(copy: (showTutorial: false, copiedTile: null));
    });
  }

  bool beginRemoval() {
    if (state.removalBusy) return false;
    _update(removalBusy: true);
    return true;
  }

  void finishRemoval() => _update(removalBusy: false);

  void _update({
    String? query,
    AccountSort? sort,
    Set<String>? filters,
    Set<String>? selection,
    Map<String, int>? used,
    CodesCopyFeedback? copy,
    bool? removalBusy,
  }) {
    state = (
      query: query ?? state.query,
      sort: sort ?? state.sort,
      filters: filters ?? state.filters,
      selectedAccounts: selection ?? state.selectedAccounts,
      localLastUsed: used ?? state.localLastUsed,
      copy: copy ?? state.copy,
      removalBusy: removalBusy ?? state.removalBusy,
    );
  }
}
