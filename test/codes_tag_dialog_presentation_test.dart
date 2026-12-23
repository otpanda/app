import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/codes/tag_dialog_presentation.dart';
import 'package:otpanda_client/organization_contract.dart';

void main() {
  test('a dialog scopes its draft and admits only one pending save', () {
    final parent = ProviderContainer();
    final first = ProviderContainer(
      parent: parent,
      overrides: [codesTagDialog.overrideWith(CodesTagDialog.new)],
    );
    final second = ProviderContainer(
      parent: parent,
      overrides: [codesTagDialog.overrideWith(CodesTagDialog.new)],
    );
    addTearDown(parent.dispose);
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    final dialog = first.read(codesTagDialog.notifier);
    dialog.edit('Work');
    expect(dialog.begin(), isTrue);
    expect(dialog.begin(), isFalse);
    expect(second.read(codesTagDialog).name, '');
    expect(second.read(codesTagDialog).saving, isFalse);
    dialog.finish(
      result: const TagSaveResult(TagSaveState.queued),
      valid: true,
      current: true,
      action: 'create a tag',
      clearOnSuccess: true,
    );
    final view = first.read(codesTagDialog);
    expect(view.name, '');
    expect(view.inputRevision, 1);
    expect(view.saving, isFalse);
    expect(view.feedback.queued, contains('server has not confirmed'));
    expect(second.read(codesTagDialog).feedback.queued, isNull);
  });

  test('invalid name retains the draft; dismissing a notice cannot allow an unsafe retry', () {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final dialog = c.read(codesTagDialog.notifier);
    dialog.edit('Work');
    expect(dialog.begin(), isTrue);
    dialog.finish(
      result: null,
      valid: false,
      current: true,
      action: 'create a tag',
      clearOnSuccess: true,
    );
    expect(c.read(codesTagDialog).name, 'Work');
    expect(c.read(codesTagDialog).feedback.nameError, 'Use a unique tag name');
    expect(dialog.begin(), isTrue);
    dialog.finish(
      result: const TagSaveResult(
        TagSaveState.unconfirmed,
        'Server unavailable',
      ),
      valid: true,
      current: true,
      action: 'create a tag',
      clearOnSuccess: true,
    );
    expect(c.read(codesTagDialog).feedback.detail, 'Server unavailable');
    dialog.dismissFailure();
    expect(c.read(codesTagDialog).feedback.failure, isNull);
    expect(c.read(codesTagDialog).unconfirmed, isTrue);
    expect(dialog.begin(), isFalse);
  });
}
