import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../organization_contract.dart';

typedef TagDialogFeedback = ({
  String? nameError,
  String? failure,
  String? detail,
  String? queued,
});

typedef TagDialogView = ({
  String name,
  int inputRevision,
  bool saving,
  bool unconfirmed,
  TagDialogFeedback feedback,
});

const _noFeedback = (
  nameError: null,
  failure: null,
  detail: null,
  queued: null,
);

/// Override inside the dialog's ProviderScope. No draft or notice is shared
/// with another opening. Organization and command authority remain external.
final codesTagDialog = NotifierProvider<CodesTagDialog, TagDialogView>(
  CodesTagDialog.new,
);

final class CodesTagDialog extends Notifier<TagDialogView> {
  @override
  TagDialogView build() => (
    name: '',
    inputRevision: 0,
    saving: false,
    unconfirmed: false,
    feedback: _noFeedback,
  );

  void edit(String name) => _update(name: name);

  bool begin() {
    if (!ref.mounted || state.saving || state.unconfirmed) return false;
    _update(saving: true, feedback: _noFeedback);
    return true;
  }

  void finish({
    required TagSaveResult? result,
    required bool valid,
    required bool current,
    required String action,
    required bool clearOnSuccess,
  }) {
    if (!ref.mounted) return;
    final queued = result?.state == TagSaveState.queued;
    final failed =
        result != null && result.state != TagSaveState.saved && !queued;
    final unconfirmed = result?.state == TagSaveState.unconfirmed;
    final reset = clearOnSuccess && valid && !failed;
    _update(
      name: reset ? '' : null,
      inputRevision: reset ? state.inputRevision + 1 : null,
      saving: false,
      unconfirmed: unconfirmed,
      feedback: (
        nameError: valid ? null : 'Use a unique tag name',
        failure: !failed
            ? null
            : unconfirmed
            ? "Couldn't confirm the tag change. Close this dialog and check your tags before trying again."
            : current
            ? "Couldn't $action. Try again."
            : "Couldn't $action. Close this dialog and reload your tags before trying again.",
        detail: failed ? result.detail : null,
        queued: queued
            ? 'Saved on this device for sync. The server has not confirmed the change.'
            : null,
      ),
    );
  }

  void retireSaving() {
    if (ref.mounted) _update(saving: false);
  }

  void dismissFailure() => _update(
    feedback: (
      nameError: state.feedback.nameError,
      failure: null,
      detail: null,
      queued: state.feedback.queued,
    ),
  );

  void _update({
    String? name,
    int? inputRevision,
    bool? saving,
    bool? unconfirmed,
    TagDialogFeedback? feedback,
  }) => state = (
    name: name ?? state.name,
    inputRevision: inputRevision ?? state.inputRevision,
    saving: saving ?? state.saving,
    unconfirmed: unconfirmed ?? state.unconfirmed,
    feedback: feedback ?? state.feedback,
  );
}
