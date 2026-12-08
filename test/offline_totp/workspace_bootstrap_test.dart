import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/offline_totp/workspace_bootstrap.dart';

Map<String, Object?> entry(String id, String role, {List? winners}) => {
  'entry': id,
  'role': role,
  'incarnation': 'inc-$id',
  'winners': winners ?? [],
};

String body(List entries, {bool complete = true}) => jsonEncode({
  'revision': 'rev1',
  'serverTime': 1,
  'entries': entries,
  'tags': [],
  'complete': complete,
});

void main() {
  test('keeps owned entries and drops shared ones', () {
    final b = WorkspaceBootstrap.parse(
      body([
        entry('a1', 'owner', winners: [
          {
            'owner': 'me',
            'incarnation': 'inc-a1',
            'field': 'label',
            'value': 'Mail',
            'editedAt': 5,
            'device': 'd1',
            'operation': 'o1',
          },
        ]),
        entry('b1', 'reader'),
      ]),
      viewerId: 'me',
    );
    expect(b.revision, 'rev1');
    expect(b.owned.map((e) => e.entryId), ['a1']);
    expect(b.ownedEntry('b1'), isNull);
    expect(b.ownedEntry('a1')!.incarnation, 'inc-a1');
    expect(b.owned.single.winners.single.value, 'Mail');
  });

  test('refuses incomplete, malformed or mismatched replies', () {
    expect(
      () => WorkspaceBootstrap.parse(body([], complete: false), viewerId: 'me'),
      throwsFormatException,
    );
    expect(
      () => WorkspaceBootstrap.parse('{', viewerId: 'me'),
      throwsFormatException,
    );
    expect(
      () => WorkspaceBootstrap.parse(
        body([entry('a1', 'owner'), entry('a1', 'owner')]),
        viewerId: 'me',
      ),
      throwsFormatException,
    );
    expect(
      () => WorkspaceBootstrap.parse(
        body([
          entry('a1', 'owner', winners: [
            {
              'owner': 'someone-else',
              'incarnation': 'inc-a1',
              'field': 'label',
              'value': 'x',
              'editedAt': 5,
              'device': 'd1',
              'operation': 'o1',
            },
          ]),
        ]),
        viewerId: 'me',
      ),
      throwsFormatException,
    );
  });
}
