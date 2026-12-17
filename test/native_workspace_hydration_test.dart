import 'package:otpanda_client/codes_frequency.dart';

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/read_workspace_controller.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';

import 'product_shell_test.dart' show FakeTransport, routes;

void main() {
  NativeWorkspaceSnapshot snapshot() => NativeWorkspaceSnapshot(
    ownerId: 'o',
    installId: 'i',
    epoch: 2,
    savedAtMs: 1000,
    entries: [const ManagedEntry('a', 'Cached', 'me', true)],
    codes: [
      ReceivedCode.fromJson({
        'entryId': 'a',
        'code': '123456',
        'receivedAt': 1000,
        'expiresAt': 3000,
      }),
    ],
    sources: [],
    unassigned: [],
  );
  test('unlocked cache hydrates immediately, keeps ownership and retains code expiry', () {
    var now = 2000;
    final b = FakeTransport(routes());
    final c = ReadWorkspaceController(bridge: b, clock: () => now);
    addTearDown(c.dispose);
    c.hydrateUnlocked(snapshot(), owner: 'o', install: 'i', epoch: 2);
    expect(c.hasLoaded, true);
    expect(c.locallyHydrated, true);
    expect(b.calls, 0);
    expect(c.store.entries.single.manage, true);
    expect(c.store.visibleCodes(now).single.value, '123456');
    now = 3000;
    expect(c.store.visibleCodes(now), isEmpty);
  });
  test('initial entries publish with owner-bound cache, and online ranking latches once', () async {
    final b = FakeTransport(
      routes(
        entries: [
          {
            'entry_id': 'a',
            'service_name': 'First',
            'capabilities': {'manage': true},
          },
          {
            'entry_id': 'b',
            'service_name': 'Second',
            'capabilities': {'manage': true},
          },
        ],
      ),
    );
    final loaded = Completer<void>();
    final cache = Completer<CachedCodesFrequency?>();
    const scope = (owner: 'o', install: 'I', epoch: 0);
    final c = ReadWorkspaceController(
      bridge: b,
      clock: () => 1000000,
      initialCodesFrequency: (owner) {
        expect(owner, 'o');
        loaded.complete();
        return cache.future;
      },
    );
    addTearDown(c.dispose);
    c.setCodesFrequencyScope(scope);
    final load = c.codesFrequencyLoad;
    final visible = <Map<String, double>?>[];
    c.addListener(() {
      if (c.hasLoaded) visible.add(c.codesFrequency);
    });
    final refresh = c.refresh();
    await loaded.future;
    expect(c.hasLoaded, isFalse);
    cache.complete((scope: scope, scores: {'b': 7.0}, current: () => true));
    await refresh;
    expect(visible.first, {'b': 7});
    c.acceptAuthenticatedCodesFrequency(
      'other',
      [
        {'entryId': 'a', 'score': 999},
      ],
      requestedScope: scope,
      requestedLoad: load,
    );
    c.acceptAuthenticatedCodesFrequency(
      'o',
      [
        {'entryId': 'a', 'score': -1},
      ],
      requestedScope: scope,
      requestedLoad: load,
    );
    expect(c.codesFrequency, {'b': 7});
    c.acceptAuthenticatedCodesFrequency(
      'o',
      [
        {'entryId': 'a', 'score': 8},
      ],
      requestedScope: scope,
      requestedLoad: load,
    );
    expect(c.authenticatedCodesFrequency, {'a': 8});
    c.acceptAuthenticatedCodesFrequency(
      'o',
      [
        {'entryId': 'b', 'score': 50},
      ],
      requestedScope: scope,
      requestedLoad: load,
    );
    expect(c.codesFrequency, {'a': 8});
    c.withdrawCachedCodesFrequency();
    expect(c.codesFrequency, {
      'a': 8,
    }, reason: 'an authenticated result is not a local projection');
    c.clear();
    expect(c.codesFrequency, isNull);
  });

  test(
    'a delayed cached rank cannot cross an exact workspace scope change',
    () async {
      final b = FakeTransport(routes());
      final started = Completer<void>();
      final hold = Completer<CachedCodesFrequency?>();
      const a = (owner: 'o', install: 'install-a', epoch: 0);
      const bScope = (owner: 'o', install: 'install-a', epoch: 1);
      final c = ReadWorkspaceController(
        bridge: b,
        clock: () => 1000000,
        initialCodesFrequency: (_) {
          started.complete();
          return hold.future;
        },
      );
      addTearDown(c.dispose);
      c.setCodesFrequencyScope(a);
      final refresh = c.refresh();
      await started.future;
      c.setCodesFrequencyScope(bScope);
      hold.complete((scope: a, scores: {'entry': 19.0}, current: () => true));
      await refresh;
      expect(c.hasLoaded, isTrue);
      expect(
        c.codesFrequency,
        isNull,
        reason: 'owner alone is not a cache proof',
      );
    },
  );

  test('scope mismatch and signed-out state cannot hydrate', () {
    final b = FakeTransport(routes());
    final c = ReadWorkspaceController(bridge: b, clock: () => 2000);
    addTearDown(c.dispose);
    expect(
      () =>
          c.hydrateUnlocked(snapshot(), owner: 'o', install: 'wrong', epoch: 2),
      throwsStateError,
    );
    expect(c.hasLoaded, false);
    b.state = 'idle';
    expect(
      () => c.hydrateUnlocked(snapshot(), owner: 'o', install: 'i', epoch: 2),
      throwsStateError,
    );
  });
  test('clock rollback hides cached codes and clear discards local UI', () {
    final b = FakeTransport(routes());
    final c = ReadWorkspaceController(bridge: b, clock: () => 999);
    addTearDown(c.dispose);
    c.hydrateUnlocked(snapshot(), owner: 'o', install: 'i', epoch: 2);
    expect(c.store.visibleCodes(999), isEmpty);
    c.clear();
    expect(c.locallyHydrated, false);
    expect(c.store.entries, isEmpty);
  });
  test(
    'fresh authenticated read replaces cached display and clears local mode',
    () async {
      final b = FakeTransport(routes());
      final c = ReadWorkspaceController(bridge: b, clock: () => 1000000);
      addTearDown(c.dispose);
      c.hydrateUnlocked(snapshot(), owner: 'o', install: 'i', epoch: 2);
      await c.refresh();
      expect(c.locallyHydrated, false);
      expect(c.store.entries, isEmpty);
    },
  );
  test('no connection keeps the saved list and marks it offline', () async {
    final b = FakeTransport(routes());
    b.handler = (_) async => const SessionResponse(503, '{}');
    final c = ReadWorkspaceController(bridge: b, clock: () => 2000);
    addTearDown(c.dispose);
    c.hydrateUnlocked(snapshot(), owner: 'o', install: 'i', epoch: 2);
    await c.refresh();
    expect(c.hasLoaded, true);
    expect(c.locallyHydrated, true);
    expect(c.offlineView, true);
    expect(c.store.entries.single.service, 'Cached');
    expect(c.store.visibleCodes(2000).single.value, '123456');
  });
  test('a failed read with nothing saved is not an offline view', () async {
    final b = FakeTransport(routes());
    b.handler = (_) async => const SessionResponse(503, '{}');
    final c = ReadWorkspaceController(bridge: b, clock: () => 2000);
    addTearDown(c.dispose);
    await c.refresh();
    expect(c.offlineView, false);
    expect(c.hasLoaded, false);
  });
  test('a hydrate during a server read does not cancel that read', () async {
    final b = FakeTransport(routes());
    final c = ReadWorkspaceController(bridge: b, clock: () => 1000000);
    addTearDown(c.dispose);
    final load = c.refresh();
    expect(c.loading, true);
    c.hydrateUnlocked(snapshot(), owner: 'o', install: 'i', epoch: 2);
    expect(c.loading, true);
    await load;
    expect(c.locallyHydrated, false);
    expect(c.offlineView, false);
  });
}
