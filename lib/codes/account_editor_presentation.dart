import 'package:flutter_riverpod/flutter_riverpod.dart';

typedef AccountEditorView = ({
  bool editing,
  bool busy,
  bool uncertain,
  bool hasRuleContent,
  String error,
  String titleDraft,
  String loginDraft,
});

final accountEditor = NotifierProvider<AccountEditor, AccountEditorView>(
  AccountEditor.new,
);

/// One details surface's form and feedback. Source checks, the staged
/// organization document and authenticated operations are owned by the caller.
final class AccountEditor extends Notifier<AccountEditorView> {
  @override
  AccountEditorView build() => (
    editing: false,
    busy: false,
    uncertain: false,
    hasRuleContent: false,
    error: '',
    titleDraft: '',
    loginDraft: '',
  );

  void edit(String title, String login) =>
      _update(editing: true, title: title, login: login);

  void cancel() => _update(editing: false, title: '', login: '');

  void titleChanged(String value) => _update(title: value);
  void loginChanged(String value) => _update(login: value);
  void rulesChanged(bool available) => _update(hasRuleContent: available);

  bool beginOperation() {
    if (state.busy || state.uncertain || !state.editing) return false;
    _update(busy: true, error: '');
    return true;
  }

  void finishOperation() => _update(busy: false);

  void showError(String message, {bool uncertain = false}) =>
      _update(error: message, uncertain: uncertain || state.uncertain);

  void dismissError() {
    if (!state.uncertain) _update(error: '');
  }

  void _update({
    bool? editing,
    bool? busy,
    bool? uncertain,
    bool? hasRuleContent,
    String? error,
    String? title,
    String? login,
  }) => state = (
    editing: editing ?? state.editing,
    busy: busy ?? state.busy,
    uncertain: uncertain ?? state.uncertain,
    hasRuleContent: hasRuleContent ?? state.hasRuleContent,
    error: error ?? state.error,
    titleDraft: title ?? state.titleDraft,
    loginDraft: login ?? state.loginDraft,
  );
}
