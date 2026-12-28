import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:otpanda_client/browser_session_contract.dart';
import 'package:otpanda_client/account_security/host_presentation.dart';
import 'package:otpanda_client/account_security/workspace_presentation.dart';
import 'package:otpanda_client/codes/workspace_presentation.dart';
import 'package:otpanda_client/read_workspace_controller.dart';
import 'package:otpanda_client/session_contract.dart';

class Bridge implements BrowserSessionBridge {
  String state = 'restored';
  final paths = <String>[];
  Future<SessionResponse> Function(String)? handler;
  @override
  String get status => state;
  @override
  Future<void> get ready async {}
  @override
  void clear() {
    state = 'idle';
  }

  @override
  void logout() {
    state = 'idle';
  }

  @override
  Future<void> start(String mode) async {}
  @override
  Future<void> passkey() async {}
  @override
  Future<SessionResponse> organize(String method, String body) async =>
      const SessionResponse(404, '{}');
  @override
  Future<SessionResponse> copied(String entryId, int createdAt) async =>
      const SessionResponse(404, '{}');
  @override
  Future<SessionResponse> read(String path) async {
    paths.add(path);
    if (handler != null) return handler!(path);
    return SessionResponse(
      200,
      jsonEncode(
        path.endsWith('/session')
            ? {'ownerId': 'owner', 'expiresAt': 1000000}
            : path.endsWith('/entries')
            ? {
                'entries': [
                  {
                    'entry_id': 'entry',
                    'service_name': 'Fictional',
                    'capabilities': {'manage': true},
                  },
                ],
              }
            : path.endsWith('/sources')
            ? {'sources': []}
            : {'records': []},
      ),
    );
  }
}

class _ImportStateBridge extends Bridge implements BrowserImportBridge {
  @override
  bool importAvailable = false;
  @override
  int importEpoch = 1;

  // A presentation source must not use any of the import operations.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'account workspace presentation follows confirmed rows without a host',
    () async {
      var now = 100;
      var owner = 'original-owner';
      var ownedId = 'owned';
      final bridge = Bridge()
        ..handler = (path) async => SessionResponse(
          200,
          jsonEncode(switch (path) {
            '/v1/manage/session' => {'ownerId': owner, 'expiresAt': 1000000},
            '/v1/manage/entries' => {
              'entries': [
                {
                  'entry_id': ownedId,
                  'service_name': 'Fictional',
                  'capabilities': {'manage': true},
                },
                {
                  'entry_id': 'received',
                  'service_name': 'Received',
                  'capabilities': {'manage': false},
                },
              ],
            },
            '/v1/manage/sources' => {'sources': []},
            _ => {'records': []},
          }),
        );
      final workspace = ReadWorkspaceController(
        bridge: bridge,
        clock: () => now,
      );
      addTearDown(workspace.dispose);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final rows = accountSharingEntries(workspace);
      final observations = <List<ManagedEntry>>[];
      container.listen(rows, (_, next) => observations.add(next));
      expect(container.read(rows), isEmpty);
      await workspace.refresh();
      await container.pump();
      final loaded = container.read(rows);
      expect(loaded.map((entry) => entry.id), ['owned']);
      expect(loaded.clear, throwsUnsupportedError);
      final reads = bridge.paths.length;
      workspace.applyEntryEdit('owned', service: 'Renamed');
      expect(container.read(rows).single.service, 'Renamed');
      expect(loaded.single.service, 'Fictional');
      await container.pump();
      expect(observations.last.single.service, 'Renamed');
      workspace.applyEntryRemoval('owned');
      expect(container.read(rows), isEmpty);
      expect(bridge.paths, hasLength(reads));

      // A replacement workspace must not reintroduce the old owner's list.
      workspace.clear();
      owner = 'replacement-owner';
      ownedId = 'replacement-row';
      now += 15001;
      await workspace.refresh();
      expect(container.read(rows).single.id, 'replacement-row');
      // Some bridge transitions only notify via the host phase, not the workspace.
      bridge.state = 'idle';
      container.read(accountHost.notifier).phase('sign-in-required');
      expect(container.read(rows), isEmpty);
    },
  );

  test(
    'account Codes chrome follows frequency and connection readback',
    () async {
      var now = 100;
      const scope = (owner: 'owner', install: 'fixture', epoch: 1);
      final bridge = Bridge();
      final workspace = ReadWorkspaceController(
        bridge: bridge,
        clock: () => now,
        initialCodesFrequency: (_) async =>
            (scope: scope, scores: {'entry': 8.0}, current: () => true),
      )..setCodesFrequencyScope(scope);
      addTearDown(workspace.dispose);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final chrome = accountCodesChrome(workspace);
      expect(container.read(chrome), (offline: false, frequency: null));
      await workspace.refresh();
      expect(container.read(chrome).frequency, {'entry': 8.0});
      now += 15001;
      bridge.handler = (_) async => const SessionResponse(503, '{}');
      await workspace.refresh();
      expect(container.read(chrome).offline, isTrue);
      expect(container.read(chrome).frequency, {'entry': 8.0});
      bridge.handler = null;
      now += 15001;
      await workspace.refresh();
      expect(container.read(chrome).offline, isFalse);
      bridge.state = 'idle';
      container.read(accountHost.notifier).phase('sign-in-required');
      expect(container.read(chrome).frequency, isNull);
    },
  );

  test(
    'Codes route paint follows an available import binding without I/O',
    () async {
      final bridge = _ImportStateBridge();
      final workspace = ReadWorkspaceController(
        bridge: bridge,
        clock: () => 100,
      );
      final container = ProviderContainer();
      addTearDown(workspace.dispose);
      addTearDown(container.dispose);
      final provider = accountCodesRouteInputs(workspace);
      final epochs = <int?>[];
      container.listen(provider, (_, next) => epochs.add(next.importEpoch));
      expect(container.read(provider).importEpoch, isNull);
      Future<void> tick() async {
        workspace.tick();
        await Future<void>.delayed(Duration.zero);
        await container.pump();
      }

      await tick();
      expect(epochs, isEmpty);
      bridge.importAvailable = true;
      await tick();
      expect(epochs, [1]);
      bridge.importEpoch++;
      await tick();
      expect(epochs, [1, 2]);
      bridge.importAvailable = false;
      await tick();
      expect(epochs, [1, 2, null]);
      expect(bridge.paths, isEmpty);
    },
  );

  testWidgets('an independent detail reads the confirmed row in that frame', (
    tester,
  ) async {
    final workspace = ReadWorkspaceController(
      bridge: Bridge(),
      clock: () => 100,
    );
    addTearDown(workspace.dispose);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final rows = accountSharingEntries(workspace);
    await workspace.refresh();
    expect(container.read(rows).single.service, 'Fictional');
    String? duringFrame;
    await tester.pumpWidget(
      Builder(
        builder: (_) {
          workspace.applyEntryEdit('entry', service: 'New label');
          duringFrame = container.read(rows).single.service;
          return const SizedBox.shrink();
        },
      ),
    );
    expect(duringFrame, 'New label');
  });

  test('mounted Codes readers agree on the immutable frame and neither owns the controller', () async {
    var now = 100;
    final bridge = Bridge();
    final controller = ReadWorkspaceController(
      bridge: bridge,
      clock: () => now,
    );
    addTearDown(controller.dispose);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final view = codesWorkspace(controller);
    final first = <CodesWorkspaceView>[], second = <CodesWorkspaceView>[];
    final a = container.listen(
      view,
      (_, next) => first.add(next),
      fireImmediately: true,
    );
    final b = container.listen(
      view,
      (_, next) => second.add(next),
      fireImmediately: true,
    );
    expect(container.read(view).phase, CodesWorkspacePhase.cleared);
    await controller.refresh();
    await container.pump();
    final loaded = container.read(view);
    expect(loaded.phase, CodesWorkspacePhase.loaded);
    expect(loaded.data.ownerId, 'owner');
    expect(loaded.data.entries.single.service, 'Fictional');
    expect(() => loaded.data.entries.clear(), throwsUnsupportedError);
    controller.applyEntryEdit('entry', service: 'Updated');
    expect(container.read(view).data.entries.single.service, 'Updated');
    await container.pump();
    expect(loaded.data.entries.single.service, 'Fictional');
    bridge.state = 'idle';
    controller.tick();
    expect(container.read(view).phase, CodesWorkspacePhase.signedOut);
    await container.pump();
    expect(container.read(view).data.ownerId, isNull);
    expect(container.read(view).data.entries, isEmpty);
    expect(first, second);
    a.close();
    b.close();
    await container.pump();
    bridge.state = 'restored';
    now += 15001;
    await controller.refresh();
    expect(controller.store.entries.single.id, 'entry');
  });

  test(
    'a borrowed rendering frame never extends a code or session lifetime',
    () async {
      final bridge = Bridge();
      bridge.handler = (path) async => switch (path) {
        '/v1/manage/session' => const SessionResponse(
          200,
          '{"ownerId":"owner","expiresAt":250}',
        ),
        '/v1/manage/entries' => const SessionResponse(
          200,
          '{"entries":[{"entry_id":"entry","label":"Fixture","capabilities":{"manage":true}}]}',
        ),
        '/v1/manage/active-codes' => const SessionResponse(
          200,
          '{"records":[{"entryId":"entry","code":"123456","receivedAt":90,"expiresAt":500}]}',
        ),
        '/v1/manage/sources' => const SessionResponse(200, '{"sources":[]}'),
        '/v1/manage/unassigned-context' => const SessionResponse(
          200,
          '{"contexts":[]}',
        ),
        '/v1/manage/unassigned' => const SessionResponse(200, '{"records":[]}'),
        _ => throw StateError('Unexpected fixture read'),
      };
      final controller = ReadWorkspaceController(
        bridge: bridge,
        clock: () => 100,
      );
      addTearDown(controller.dispose);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await controller.refresh();
      final frame = container.read(codesWorkspace(controller)).data;
      expect(frame.visibleCodes(89), isEmpty);
      expect(frame.visibleCodes(249).single.entryId, 'entry');
      expect(frame.visibleCodes(250), isEmpty);
      expect(frame.visibleCodes(501), isEmpty);
    },
  );

  test('one refresh uses six read endpoints including optional review context and gates rapid retries', () async {
    var now = 100;
    final bridge = Bridge();
    final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
    await c.refresh();
    expect(bridge.paths.length, 6);
    expect(c.store.entries.single.id, 'entry');
    await c.refresh();
    expect(bridge.paths.length, 6);
    expect(c.refreshWaitMs, 15000);
    now += 15000;
    await c.refresh();
    expect(bridge.paths.length, 12);
    c.dispose();
  });
  test('a server-confirmed change is not swallowed by the refresh window', () async {
    var now = 100;
    final bridge = Bridge();
    final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
    int entryReads() =>
        bridge.paths.where((p) => p.endsWith('/entries')).length;
    // The delete's own read closed the 15 s window.
    await c.refresh();
    expect(entryReads(), 1);
    expect(c.refreshWaitMs, 15000);
    // Settings is open over Codes and the restore comes back confirmed.
    c.suspend();
    c.refreshAfterMutation(confirmed: true);
    c.resume();
    await c.refreshAfterReturn();
    // A confirmed change is not a speculative read: the window must not drop it,
    // and the return from Settings must actually read (app#723).
    expect(entryReads(), 2);
    c.dispose();
  });
  test('confirmed removal survives a stale in-flight read, then permits a new grant', () async {
    var now = 100;
    final bridge = Bridge();
    final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
    await c.refresh();
    now += 15000;
    final pending = Completer<SessionResponse>();
    bridge.handler = (path) async {
      if (path.endsWith('/entries')) return pending.future;
      return SessionResponse(
        200,
        jsonEncode(
          path.endsWith('/session')
              ? {'ownerId': 'owner', 'expiresAt': 1000000}
              : path.endsWith('/sources')
              ? {'sources': []}
              : {'records': []},
        ),
      );
    };
    final loading = c.refresh();
    await Future<void>.delayed(Duration.zero);
    c.applyEntryRemoval('entry');
    expect(c.store.entries, isEmpty);
    pending.complete(
      const SessionResponse(
        200,
        '{"entries":[{"entry_id":"entry","service_name":"Fictional","capabilities":{"manage":true}}]}',
      ),
    );
    await loading;
    expect(c.store.entries, isEmpty);
    // A fresh post-confirmation read is authoritative, including a new grant.
    now += 15000;
    bridge.handler = null;
    await c.refresh();
    expect(c.store.entries.single.id, 'entry');
    c.dispose();
  });
  test(
    'background clears populated data and suppresses late response',
    () async {
      var now = 100;
      final bridge = Bridge();
      final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
      await c.refresh();
      expect(c.store.entries, isNotEmpty);
      expect(c.hasLoaded, true);
      c.suspend();
      expect(c.hasLoaded, false);
      expect(c.store.entries, isEmpty);
      c.resume();
      now += 15000;
      final pending = Completer<SessionResponse>();
      bridge.handler = (_) => pending.future;
      final loading = c.refresh();
      c.suspend();
      pending.complete(
        SessionResponse(
          200,
          jsonEncode({'ownerId': 'owner', 'expiresAt': 1000000}),
        ),
      );
      await loading;
      expect(c.store.entries, isEmpty);
      expect(c.loading, false);
      expect(bridge.paths.length, 7);
      c.dispose();
    },
  );
  test(
    '401 clears browser authority and transient failures remain retryable',
    () async {
      var now = 100;
      final bridge = Bridge();
      bridge.handler = (_) async => const SessionResponse(503, '{}');
      final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
      await c.refresh();
      expect(c.message, 'Could not load codes. Try again.');
      expect(bridge.status, 'restored');
      now += 15000;
      bridge.handler = (_) async => const SessionResponse(401, '{}');
      await c.refresh();
      expect(bridge.status, 'idle');
      expect(c.store.entries, isEmpty);
      expect(c.message, 'Your session ended. Sign in again.');
      c.dispose();
    },
  );
  test(
    'clock alone never starts snapshot reads, including failed initial load',
    () async {
      var now = 100;
      final bridge = Bridge();
      final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
      c.tick();
      await Future<void>.delayed(Duration.zero);
      expect(bridge.paths, isEmpty);
      await c.refresh();
      now += 120000;
      c.tick();
      await Future<void>.delayed(Duration.zero);
      expect(bridge.paths.length, 6);
      c.suspend();
      c.resume();
      now += 15000;
      c.tick();
      await Future<void>.delayed(Duration.zero);
      expect(bridge.paths.length, 6);
      c.dispose();
    },
  );
  test(
    'hint-driven refresh retains snapshot during request and transient failure',
    () async {
      var now = 100;
      final bridge = Bridge();
      final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
      await c.refresh();
      final previous = c.store;
      now += 30000;
      final pending = Completer<SessionResponse>();
      bridge.handler = (_) => pending.future;
      final loading = c.refresh();
      expect(c.store, same(previous));
      expect(c.store.entries, isNotEmpty);
      c.suspend(preserve: true);
      c.resume();
      expect(c.store.entries, isNotEmpty);
      pending.complete(const SessionResponse(503, '{}'));
      await loading;
      expect(c.store, same(previous));
      now += 30000;
      bridge.handler = (_) async => const SessionResponse(503, '{}');
      await c.refresh();
      expect(c.store.entries, isNotEmpty);
      expect(c.hasLoaded, true);
      now += 30000;
      bridge.handler = (_) async => const SessionResponse(401, '{}');
      await c.refresh();
      expect(c.store.entries, isEmpty);
      expect(c.signedIn, false);
      c.dispose();
    },
  );
  test(
    '401 while returning from preserved settings clears retained codes',
    () async {
      var now = 100;
      final bridge = Bridge();
      final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
      await c.refresh();
      c.suspend(preserve: true);
      expect(c.store.entries, isNotEmpty);
      c.resume();
      now += 30000;
      bridge.handler = (_) async => const SessionResponse(401, '{}');
      await c.refresh();
      expect(c.store.entries, isEmpty);
      expect(c.signedIn, false);
      c.dispose();
    },
  );
  test('session expiry clears entry metadata on the next clock tick', () async {
    var now = 100;
    final bridge = Bridge();
    final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
    await c.refresh();
    now = 1000000;
    c.tick();
    expect(c.store.entries, isEmpty);
    expect(c.signedIn, false);
    c.dispose();
  });
  test('fresh completed login can reset an ended workspace but ordinary refresh cannot', () async {
    final bridge = Bridge();
    bridge.handler = (_) async => const SessionResponse(401, '{}');
    final c = ReadWorkspaceController(bridge: bridge, clock: () => 100);
    await c.refresh();
    expect(c.sessionEnded, true);
    bridge.state = 'restored';
    await c.refresh();
    expect(c.sessionEnded, true);
    c.resetSession();
    bridge.handler = null;
    await c.refresh();
    expect(c.store.entries.single.id, 'entry');
    c.dispose();
  });
  test('assigned and private copy recheck expiry and never write expired clipboard data', () async {
    var now = 100;
    final bridge = Bridge();
    bridge.handler = (path) async => SessionResponse(
      200,
      jsonEncode(
        path.endsWith('/session')
            ? {'ownerId': 'owner', 'expiresAt': 1000000}
            : path.endsWith('/entries')
            ? {
                'entries': [
                  {
                    'entry_id': 'entry',
                    'service_name': 'Fictional',
                    'capabilities': {'manage': true},
                  },
                ],
              }
            : path.endsWith('/sources')
            ? {
                'sources': [
                  {'source_id': 'source', 'kind': 'sms', 'label': 'Fictional'},
                ],
              }
            : path.endsWith('/active-codes')
            ? {
                'records': [
                  {
                    'entryId': 'entry',
                    'code': '123456',
                    'receivedAt': 0,
                    'expiresAt': 200,
                  },
                ],
              }
            : {
                'records': [
                  {
                    'sourceId': 'source',
                    'eventId': 'event',
                    'code': '654321',
                    'receivedAt': 0,
                    'expiresAt': 200,
                  },
                ],
              },
      ),
    );
    final writes = <Object?>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') writes.add(call.arguments);
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
    await c.refresh();
    final assigned = c.store.visibleCodes(now).single,
        private = c.store.visibleUnassigned(now).single;
    expect(c.canCopyAssigned(assigned), true);
    expect(c.canCopyPrivate(private), true);
    await c.copyAssigned(assigned);
    await c.copyPrivate(private);
    expect(writes.length, 2);
    writes.clear();
    now = 200;
    expect(c.canCopyAssigned(assigned), false);
    expect(c.canCopyPrivate(private), false);
    await c.copyAssigned(assigned);
    await c.copyPrivate(private);
    expect(writes, isEmpty);
    c.dispose();
  });
  test('429 extends manual refresh cooldown to sixty seconds', () async {
    var now = 100;
    final bridge = Bridge();
    bridge.handler = (_) async => const SessionResponse(429, '{}');
    final c = ReadWorkspaceController(bridge: bridge, clock: () => now);
    await c.refresh();
    expect(c.refreshWaitMs, 60000);
    now += 59999;
    await c.refresh();
    expect(bridge.paths.length, 1);
    expect(c.canRefresh, false);
    now++;
    expect(c.canRefresh, true);
    await c.refresh();
    expect(bridge.paths.length, 2);
    c.dispose();
  });
}
