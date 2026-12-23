import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/account_sort.dart';
import 'package:otpanda_client/codes/interaction_presentation.dart';

void main() {
  test('all subscribers see one immutable interaction state', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final interaction = container.read(codesInteraction.notifier);
    interaction.bind(Object(), 'owner');
    final first = <CodesInteractionView>[];
    final second = <CodesInteractionView>[];
    final a = container.listen(codesInteraction, (_, next) => first.add(next));
    final b = container.listen(codesInteraction, (_, next) => second.add(next));
    addTearDown(a.close);
    addTearDown(b.close);
    final tags = {'tag/a'};
    interaction.filter(tags);
    tags.add('tag/b');
    interaction.search('Mail');
    interaction.toggle('mail-account');
    interaction.used('mail-account', 42);
    interaction.sort(AccountSort.lastUsed);
    expect(first, second);
    expect(first.length, 5);
    final result = first.last;
    expect(result.filters, {'tag/a'});
    expect(result.query, 'Mail');
    expect(result.selectedAccounts, {'mail-account'});
    expect(result.localLastUsed, {'mail-account': 42});
    expect(result.sort, AccountSort.lastUsed);
    expect(() => result.selectedAccounts.clear(), throwsUnsupportedError);
    expect(() => result.localLastUsed.clear(), throwsUnsupportedError);
  });

  test(
    'bulk operation is exclusive within its workspace and resets on rebind',
    () {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      final notifier = c.read(codesInteraction.notifier);
      final first = Object(), second = Object();
      notifier.bind(first, 'owner');
      final stillFirst = notifier.capture();
      expect(notifier.beginRemoval(), isTrue);
      expect(notifier.beginRemoval(), isFalse);
      expect(c.read(codesInteraction).removalBusy, isTrue);
      notifier.bind(second, 'owner');
      expect(stillFirst(), isFalse);
      expect(c.read(codesInteraction).removalBusy, isFalse);
      expect(notifier.beginRemoval(), isTrue);
      notifier.finishRemoval();
      expect(c.read(codesInteraction).removalBusy, isFalse);
    },
  );

  testWidgets('scope replacement clears feedback and cancels its timer', (
    t,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(codesInteraction.notifier);
    final controller = Object();
    notifier.bind(controller, 'first');
    notifier.copyPreferenceLoaded(seen: false);
    expect(container.read(codesInteraction).copy.showTutorial, isTrue);
    notifier.copied('entry/same');
    expect(container.read(codesInteraction).copy.copiedTile, 'entry/same');
    await t.pump(const Duration(milliseconds: 900));
    notifier.bind(controller, 'second');
    expect(container.read(codesInteraction).copy.copiedTile, isNull);
    notifier.copied('entry/second');
    await t.pump(const Duration(milliseconds: 600));
    expect(container.read(codesInteraction).copy.copiedTile, 'entry/second');
    await t.pump(const Duration(milliseconds: 800));
    expect(container.read(codesInteraction).copy.copiedTile, isNull);
    expect(container.read(codesInteraction).copy.showTutorial, isFalse);
  });

  test('replacement controller or owner clears drafts and invalidates old feedback', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final interaction = container.read(codesInteraction.notifier);
    final first = Object(), second = Object();
    interaction.bind(first, 'owner');
    interaction.search('Scoped query');
    interaction.toggle('entry');
    interaction.filter({'tag/old'});
    interaction.sort(AccountSort.nameAscending);
    interaction.used('entry', 25);
    final fromFirst = interaction.capture();
    expect(interaction.bind(first, 'owner'), isFalse);
    expect(fromFirst(), isTrue);
    expect(interaction.bind(second, 'owner'), isTrue);
    expect(fromFirst(), isFalse);
    final after = container.read(codesInteraction);
    expect(after.query, isEmpty);
    expect(after.filters, isEmpty);
    expect(after.selectedAccounts, isEmpty);
    expect(after.localLastUsed, isEmpty);
    expect(after.sort, AccountSort.nameAscending);
    final fromSecond = interaction.capture();
    expect(interaction.bind(second, 'other'), isFalse);
    expect(fromSecond(), isFalse);
    expect(fromFirst(), isFalse);
  });
}
