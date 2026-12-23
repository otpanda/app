import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/codes/workspace_presentation.dart';
import 'package:otpanda_client/organization_contract.dart';

Map<String, dynamic> organizationDocument({String label = 'Work'}) => {
  'revision': 4,
  'tags': [
    {'id': 'work', 'label': label},
  ],
  'entries': [
    {
      'entryId': 'alpha',
      'pinned': true,
      'tagIds': ['work'],
    },
    {'entryId': 'beta', 'pinned': true, 'tagIds': <String>[]},
  ],
  'ranking': [
    {'entryId': 'alpha', 'score': 42, 'lastUsedAt': 86400000},
  ],
};

void main() {
  test(
    'borrowed tag store shares new renders, retains immutable snapshots',
    () async {
      final store = OrganizationStore()..reconcileEntries(['alpha', 'beta']);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final provider = codesOrganization(store);
      final left = container.listen(provider, (_, _) {});
      final right = container.listen(provider, (_, _) {});
      final before = left.read()!;
      expect(right.read(), same(before));

      store.restore(organizationDocument(), ['alpha', 'beta']);
      await Future<void>.value();
      final restored = right.read()!;
      expect(left.read(), same(restored));
      expect(restored.tags.single.label, 'Work');
      expect(restored.preferencesFor('alpha')!.tagIds, {'work'});
      expect(restored.preferencesFor('alpha')!.pinned, isTrue);
      expect(restored.scoreFor('alpha'), 42);
      expect(restored.lastUsedDayFor('alpha'), 86400000);
      expect(() => restored.tags.clear(), throwsUnsupportedError);
      expect(
        () => restored.preferencesFor('alpha')!.tagIds.clear(),
        throwsUnsupportedError,
      );

      store.renameTag('work', 'Home');
      store.setTags('alpha', []);
      store.setPinned('alpha', false);
      await Future<void>.value();
      final edited = left.read()!;
      expect(
        store.revision,
        4,
        reason: 'optimistic edits need no new server revision',
      );
      expect(edited.tags.single.label, 'Home');
      expect(edited.preferencesFor('alpha')!.tagIds, isEmpty);
      expect(edited.preferencesFor('alpha')!.pinned, isFalse);
      expect(restored.tags.single.label, 'Work');
      expect(restored.preferencesFor('alpha')!.tagIds, {'work'});
      expect(restored.preferencesFor('alpha')!.pinned, isTrue);
      expect(before.tags, isEmpty);
      expect(before.preferencesFor('alpha')!.pinned, isFalse);

      final next = OrganizationStore()..reconcileEntries(['alpha']);
      final replacement = container.listen(codesOrganization(next), (_, _) {});
      expect(replacement.read()!.tags, isEmpty);
      expect(replacement.read()!.preferencesFor('alpha')!.pinned, isFalse);
      store.clear();
      await Future<void>.value();
      expect(left.read()!.tags, isEmpty);
      expect(right.read()!.preferencesFor('alpha'), isNull);
      expect(right.read()!.scoreFor('alpha'), 0);
      left.close();
      right.close();
      replacement.close();
    },
  );

  test('restore, optimistic batch, rollback and clear publish complete states only', () {
    final store = OrganizationStore();
    final frames = <OrganizationView>[];
    final close = store.listenToPresentation(() => frames.add(store.view()));
    store.restore(organizationDocument(), ['alpha', 'beta']);
    expect(frames, hasLength(1));
    expect(frames.single.tags.single.label, 'Work');
    expect(frames.single.preferencesFor('alpha')!.tagIds, {'work'});
    expect(frames.single.preferencesFor('alpha')!.pinned, isTrue);
    expect(frames.single.preferencesFor('beta')!.pinned, isTrue);
    expect(frames.single.scoreFor('alpha'), 42);

    final before = store.document();
    expect(
      () => store.setPinnedFor(['alpha', 'unknown'], false),
      throwsArgumentError,
    );
    expect(
      () => store.restore(
        {...organizationDocument(), 'tags': 'invalid'},
        ['alpha'],
      ),
      throwsArgumentError,
    );
    expect(frames, hasLength(1));
    store.setPinnedFor(['alpha', 'beta'], false);
    expect(frames, hasLength(2));
    expect(frames.last.preferencesFor('alpha')!.pinned, isFalse);
    expect(frames.last.preferencesFor('beta')!.pinned, isFalse);
    final undo = store.rollbackIfUnchanged(before);
    expect(undo(), isTrue);
    expect(frames, hasLength(3));
    expect(frames.last.preferencesFor('alpha')!.pinned, isTrue);
    expect(frames.last.preferencesFor('beta')!.pinned, isTrue);
    expect(frames.last.scoreFor('alpha'), 42);

    store.setPinned('alpha', false);
    final retiredUndo = store.rollbackIfUnchanged(before);
    store.renameTag('work', 'Latest');
    expect(retiredUndo(), isFalse);
    expect(frames, hasLength(5));
    expect(frames.last.tags.single.label, 'Latest');
    store.deleteTag('work');
    expect(frames.last.tags, isEmpty);
    expect(frames.last.preferencesFor('alpha')!.tagIds, isEmpty);
    store.clear();
    expect(frames, hasLength(7));
    expect(frames.last.preferencesFor('alpha'), isNull);
    expect(frames.last.scoreFor('alpha'), 0);
    close();
    store.reconcileEntries(['beta']);
    expect(frames, hasLength(7));
  });
}
