import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'models.dart';

/// The temporary demo owns only its own fixture data; it is never bound to a
/// live account, code store, or persistence adapter.
typedef DemoWorkspaceView = ({
  int tab,
  String query,
  List<AccountEntry> entries,
  Map<String, String> codes,
  bool unassigned,
  bool sourceRevoked,
  bool tokenRevoked,
});
typedef DemoWorkspaceSeed = ({int initialTab, bool empty});

final demoWorkspace =
    NotifierProvider.family<
      DemoWorkspace,
      DemoWorkspaceView,
      DemoWorkspaceSeed
    >(DemoWorkspace.new);

final class DemoWorkspace extends Notifier<DemoWorkspaceView> {
  DemoWorkspace(this.seed);
  final DemoWorkspaceSeed seed;

  @override
  DemoWorkspaceView build() => (
    tab: seed.initialTab,
    query: '',
    entries: seed.empty
        ? const []
        : const [
            AccountEntry('north', 'Northstar', 'alex@example.test', true),
            AccountEntry('harbor', 'Harbor', 'team@example.test', false),
            AccountEntry('orchard', 'Orchard', 'alex-work', true),
          ],
    codes: seed.empty ? const {} : const {'north': '123456'},
    unassigned: !seed.empty,
    sourceRevoked: false,
    tokenRevoked: false,
  );

  void _update({
    int? tab,
    String? query,
    List<AccountEntry>? entries,
    Map<String, String>? codes,
    bool? unassigned,
    bool? sourceRevoked,
    bool? tokenRevoked,
  }) {
    state = (
      tab: tab ?? state.tab,
      query: query ?? state.query,
      entries: entries == null ? state.entries : List.unmodifiable(entries),
      codes: codes == null ? state.codes : Map.unmodifiable(codes),
      unassigned: unassigned ?? state.unassigned,
      sourceRevoked: sourceRevoked ?? state.sourceRevoked,
      tokenRevoked: tokenRevoked ?? state.tokenRevoked,
    );
  }

  void navigate(int tab) => _update(tab: tab, query: '');
  void search(String query) => _update(query: query);
  void revokeSource() => _update(sourceRevoked: true);
  void revokeToken() => _update(tokenRevoked: true);

  void assign(String entryId) {
    if (!state.unassigned ||
        !state.entries.any((entry) => entry.id == entryId && entry.manage)) {
      return;
    }
    _update(codes: {...state.codes, entryId: '654321'}, unassigned: false);
  }

  void save(AccountEntry entry, {required bool replacing}) {
    final index = state.entries.indexWhere((other) => other.id == entry.id);
    if (index == -1 && replacing) return;
    final entries = [...state.entries];
    if (index == -1) {
      entries.add(entry);
    } else {
      entries[index] = entry;
    }
    _update(entries: entries);
  }

  void remove(String entryId) {
    final codes = {...state.codes}..remove(entryId);
    _update(
      entries: state.entries.where((e) => e.id != entryId).toList(),
      codes: codes,
    );
  }
}
