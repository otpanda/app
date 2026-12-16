import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/offline_organization_intents.dart';
import 'package:otpanda_client/offline_totp/workspace_edit_journal.dart';

Map<String, Object?> tag(String id, String label) => {'id': id, 'label': label};
Map<String, Object?> row(
  String entryId, {
  bool pinned = false,
  List<String> tags = const [],
}) => {'entryId': entryId, 'pinned': pinned, 'tagIds': tags};
Map<String, Object?> draft(
  List<Map<String, Object?>> tags,
  List<Map<String, Object?>> entries,
) => {'tags': tags, 'entries': entries};

void main() {
  var seq = 0;
  List<OfflineOrganizationIntent> plan(
    Map<String, Object?>? before,
    Map<String, Object?> after,
  ) => OfflineOrganizationDraft.plan(
    before: before,
    after: after,
    owned: {'fresh', 'known'},
    incarnations: {'known': 'server-incarnation'},
    stamp: () => EditStamp(123, 'device', 'op-${++seq}'),
  );
  test('clean-slate pin and new tag/membership are queued without server incarnation', () {
    final work = plan(
      null,
      draft(
        [tag('first', 'First')],
        [
          row('fresh', pinned: true, tags: ['first']),
        ],
      ),
    );
    expect(
      work.map((e) => (e.action, e.entry, e.incarnation, e.tag, e.value)),
      [
        (OfflineOrganizationAction.createTag, null, null, 'first', 'First'),
        (OfflineOrganizationAction.pin, 'fresh', null, null, true),
        (OfflineOrganizationAction.membership, 'fresh', null, 'first', true),
      ],
    );
    for (final entry in work) {
      final replay = OfflineOrganizationIntent.fromJson(entry.toJson());
      expect(replay.toJson(), entry.toJson());
      expect(replay.stamp.editedAtMs, 123);
    }
  });
  test('offline rename and delete keep independent row deltas and the existing incarnation', () {
    final before = draft(
      [tag('keep', 'Old'), tag('remove', 'Remove'), tag('leave', 'Leave')],
      [
        row('known', pinned: true, tags: ['keep', 'remove']),
        row('fresh', pinned: true, tags: ['leave']),
      ],
    );
    final after = draft(
      [tag('keep', 'Renamed'), tag('leave', 'Leave')],
      [
        row('known', tags: ['keep', 'leave']),
      ],
    );
    final work = plan(before, after);
    expect(
      work.map((e) => (e.action, e.entry, e.incarnation, e.tag, e.value)),
      [
        (OfflineOrganizationAction.deleteTag, null, null, 'remove', null),
        (OfflineOrganizationAction.renameTag, null, null, 'keep', 'Renamed'),
        (
          OfflineOrganizationAction.pin,
          'known',
          'server-incarnation',
          null,
          false,
        ),
        (
          OfflineOrganizationAction.membership,
          'known',
          'server-incarnation',
          'leave',
          true,
        ),
      ],
    );
  });
  test('missing metadata and no edit do not invent removals', () {
    expect(plan(null, draft([], [row('fresh'), row('known')])), isEmpty);
  });
  test(
    'a draft cannot write unknown/shared items or malformed preferences',
    () {
      expect(
        () => plan(null, draft([], [row('shared', pinned: true)])),
        throwsFormatException,
      );
      expect(
        () => plan(
          null,
          draft(
            [tag('valid', 'Valid')],
            [
              row('known', tags: ['valid', 'valid']),
            ],
          ),
        ),
        throwsFormatException,
      );
      expect(
        () => plan(
          null,
          draft(
            [tag('valid', 'Valid')],
            [
              row('known', tags: ['unknown']),
            ],
          ),
        ),
        throwsArgumentError,
      );
    },
  );
}
