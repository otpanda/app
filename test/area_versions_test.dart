import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/read_workspace_controller.dart';
import 'package:otpanda_client/session_contract.dart';

import 'read_workspace_controller_test.dart' show Bridge;

class VersionsBridge extends Bridge implements WorkspaceVersionsBridge {
  VersionsBridge(this.versions);
  SessionResponse Function(WorkspaceAreaVersions held)? versions;
  final asked = <WorkspaceAreaVersions>[];
  @override
  Future<SessionResponse> readVersions(WorkspaceAreaVersions held) async {
    asked.add(held);
    return versions!(held);
  }
}

SessionResponse versionsAnswer(
  Map<String, int> versions,
  List<String> changed,
) => SessionResponse(200, jsonEncode({'versions': versions, 'changed': changed}));

const all = {'entries': 3, 'organization': 4, 'sources': 5, 'account': 6};

/// The api's answer: an area is changed exactly when the version the client
/// sent differs from the one the server holds. A client that holds nothing (all
/// zeros) is therefore told every area changed - which is what makes the first
/// read a full one.
SessionResponse apiAnswer(
  WorkspaceAreaVersions held, [
  Map<String, int> current = all,
]) {
  int heldValue(String name) => switch (name) {
    'entries' => held.entries,
    'organization' => held.organization,
    'sources' => held.sources,
    _ => held.account,
  };
  return versionsAnswer(current, [
    for (final name in workspaceAreaNames)
      if (heldValue(name) != current[name]) name,
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the held versions become the query, in a fixed order', () {
    expect(
      workspaceVersionsQuery(
        (entries: 3, organization: 4, sources: 5, account: 6),
      ),
      'entries=3&organization=4&sources=5&account=6',
    );
  });

  test('an answer is read only when it is one this client understands', () {
    final parsed = parseWorkspaceVersions(
      jsonEncode({
        'versions': all,
        'changed': ['entries', 'unknown-area', 5],
      }),
    );
    expect(parsed, isNotNull);
    expect(parsed!.versions, (entries: 3, organization: 4, sources: 5, account: 6));
    expect(parsed.changed, {'entries'}, reason: 'only the known areas');
    for (final body in [
      '{}',
      '[]',
      jsonEncode({'versions': all}),
      jsonEncode({'versions': {'entries': 1}, 'changed': []}),
      jsonEncode({
        'versions': {...all, 'sources': -1},
        'changed': [],
      }),
      'not json',
    ]) {
      expect(parseWorkspaceVersions(body), isNull, reason: body);
    }
  });

  test('a load that is told the entries did not change keeps the held ones', () async {
    final paths = <String>[];
    final held = [ManagedEntry.fromJson({
      'entry_id': 'held',
      'service_name': 'Northstar',
      'capabilities': {'manage': true},
    })];
    final store = CodeStore(_Transport((path) async {
      paths.add(path);
      if (path.endsWith('/session')) {
        return SessionResponse(200, jsonEncode({'ownerId': 'owner', 'expiresAt': 9999}));
      }
      if (path.endsWith('/active-codes')) {
        return SessionResponse(200, jsonEncode({
          'records': [
            {'entryId': 'held', 'code': '111111', 'receivedAt': 100, 'expiresAt': 9000},
            {'entryId': 'gone', 'code': '222222', 'receivedAt': 100, 'expiresAt': 9000},
          ],
        }));
      }
      if (path.endsWith('/unassigned')) return SessionResponse(200, jsonEncode({'records': []}));
      if (path.endsWith('/sources')) return SessionResponse(200, jsonEncode({'sources': []}));
      return SessionResponse(404, '{}');
    }));
    await store.load(() => 100, includePrivateInbox: true, heldEntries: held);
    expect(paths, isNot(contains('/v1/manage/entries')));
    expect(store.entries.single.id, 'held');
    expect(store.visibleCodes(100).map((c) => c.value), ['111111'],
        reason: 'a code for an entry we no longer hold is dropped');
  });

  test('a load that is told the sources did not change keeps the held ones', () async {
    final paths = <String>[];
    final store = CodeStore(_Transport((path) async {
      paths.add(path);
      if (path.endsWith('/session')) {
        return SessionResponse(200, jsonEncode({'ownerId': 'owner', 'expiresAt': 9999}));
      }
      if (path.endsWith('/entries')) {
        return SessionResponse(200, jsonEncode({'entries': [
          {'entry_id': 'a', 'service_name': 'Northstar', 'capabilities': {'manage': true}},
        ]}));
      }
      if (path.endsWith('/active-codes') || path.endsWith('/unassigned')) {
        return SessionResponse(200, jsonEncode({'records': []}));
      }
      return SessionResponse(404, '{}');
    }));
    await store.load(
      () => 100,
      includePrivateInbox: true,
      heldSources: [PrivateSource.fromJson({
        'source_id': 'held-source',
        'kind': 'sms',
        'label': 'Phone',
        'revoked_at': null,
      })],
    );
    expect(paths, isNot(contains('/v1/manage/sources')));
    expect(store.sources.single.id, 'held-source');
  });

  test('a probe that says nothing moved reads the codes and nothing else', () async {
    var now = 100;
    final bridge = VersionsBridge(apiAnswer);
    final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
    addTearDown(c.dispose);
    await c.refresh(probeAreas: true);
    expect(c.areaVersions, (entries: 3, organization: 0, sources: 5, account: 0),
        reason: 'organization and account advance only for a handler that reports '
            'a landed refetch, and none is set here');
    bridge.paths.clear();
    bridge.asked.clear();
    // A resume asks before it reads. The refresh gate is 15 s wide.
    now += 15000;
    await c.refresh(probeAreas: true);
    expect(bridge.asked.single, (entries: 3, organization: 0, sources: 5, account: 0));
    expect(bridge.paths, isNot(contains('/v1/manage/entries')));
    expect(bridge.paths, isNot(contains('/v1/manage/sources')));
    expect(bridge.paths, contains('/v1/manage/active-codes'));
    expect(c.store.entries.single.id, 'entry', reason: 'the held entry survives');
  });

  test('a probe that says the entries moved reads them', () async {
    var now = 100;
    final bridge = VersionsBridge(apiAnswer);
    final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
    addTearDown(c.dispose);
    await c.refresh(probeAreas: true);
    bridge.paths.clear();
    bridge.versions = (_) => versionsAnswer(
      {...all, 'entries': 4},
      const ['entries', 'organization'],
    );
    now += 15000;
    final areas = <Set<String>>[];
    c.onAreasChanged = (changed) async {
      areas.add(changed);
      return changed;
    };
    await c.refresh(probeAreas: true);
    expect(bridge.paths, contains('/v1/manage/entries'));
    expect(c.areaVersions!.entries, 4);
    expect(areas.single, {'entries', 'organization'},
        reason: 'the bootstrap and organization read are told to refetch');
    expect(c.areaVersions!.organization, all['organization'],
        reason: 'a refetch that landed advances the organization area');
    expect(c.areaVersions!.account, 0,
        reason: 'nothing reads the account area here, so it never advances');
  });

  test('a failed organization refetch leaves its version behind', () async {
    var now = 100;
    final bridge = VersionsBridge(apiAnswer);
    final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
    addTearDown(c.dispose);
    await c.refresh(probeAreas: true);
    bridge.versions = (_) => versionsAnswer(
      {...all, 'organization': 9},
      const ['organization'],
    );
    // A handler that lands the refetch first, so the version starts at the
    // version the answer carried (9).
    c.onAreasChanged = (changed) async => changed;
    now += 15000;
    await c.refresh(probeAreas: true);
    expect(c.areaVersions!.organization, 9);
    var attempts = 0;
    c.onAreasChanged = (changed) async {
      attempts++;
      return const <String>{};
    };
    now += 15000;
    await c.refresh(probeAreas: true);
    expect(attempts, 1);
    expect(c.areaVersions!.organization, 9,
        reason: 'the refetch did not land, so the version must not advance');
    // The next probe therefore asks for it again rather than staying stale.
    now += 15000;
    await c.refresh(probeAreas: true);
    expect(attempts, 2);
  });

  test('a sign-out forgets the versions, so the next probe reads everything', () async {
    var now = 100;
    final bridge = VersionsBridge(apiAnswer);
    final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
    addTearDown(c.dispose);
    await c.refresh(probeAreas: true);
    expect(c.areaVersions, isNotNull);
    // The same owner re-admitted, or another one: the store is empty here, so an
    // "unchanged" answer would publish an empty list over the real one.
    bridge.versions = (held) => versionsAnswer(
      {...all, 'entries': 9},
      held.entries == 0 ? const ['entries'] : const [],
    );
    c.clear();
    expect(c.areaVersions, isNull);
    bridge.paths.clear();
    now += 15000;
    await c.refresh(probeAreas: true);
    expect(bridge.asked.last, (entries: 0, organization: 0, sources: 0, account: 0));
    expect(bridge.paths, contains('/v1/manage/entries'),
        reason: 'a device that holds nothing reads the list');
    expect(c.store.entries, isNotEmpty);
  });

  test('a versions read that fails falls back to the full read', () async {
    for (final answer in [
      const SessionResponse(404, '{}'),
      const SessionResponse(503, '{}'),
      const SessionResponse(200, 'not a versions answer'),
    ]) {
      final bridge = VersionsBridge((_) => answer);
      final c = ReadWorkspaceController(bridge: bridge, clock: () => 100);
      await c.refresh(probeAreas: true);
      expect(bridge.paths, contains('/v1/manage/entries'), reason: '${answer.status}');
      expect(bridge.paths, contains('/v1/manage/sources'));
      expect(c.areaVersions, isNull);
      c.dispose();
    }
  });

  test('a bridge without the versions read is never asked', () async {
    final bridge = Bridge();
    final c = ReadWorkspaceController(bridge: bridge, clock: () => 100);
    addTearDown(c.dispose);
    await c.refresh(probeAreas: true);
    expect(bridge.paths, contains('/v1/manage/entries'));
    expect(c.areaVersions, isNull);
  });
}

class _Transport implements SessionTransport {
  _Transport(this.handler);
  final Future<SessionResponse> Function(String) handler;
  @override
  Future<SessionResponse> getManagement(String path) => handler(path);
  @override
  Future<void> close() async {}
}
