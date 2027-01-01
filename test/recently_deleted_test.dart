import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/recently_deleted.dart';
import 'package:otpanda_client/otp_notice.dart';

const _now = 1800000000000; // fixed wall clock for every case

DeletedEntry _entry(String id, {String label = 'Mail', int hoursLeft = 47}) =>
    DeletedEntry(
      id: id,
      label: label,
      deletedAt: DateTime.fromMillisecondsSinceEpoch(_now, isUtc: true),
      expiresAt: DateTime.fromMillisecondsSinceEpoch(
        _now + hoursLeft * 3600000,
        isUtc: true,
      ),
    );

class _FakeBin implements EntryBinBridge {
  _FakeBin({
    this.entries = const [],
    this.failRead = false,
    this.failRestore = false,
    this.serverUnavailable = false,
  });
  List<DeletedEntry> entries;
  bool failRead;
  bool failRestore;

  /// The read succeeded with local knowledge only, as an offline device does.
  bool serverUnavailable;
  final List<String> restored = [];

  @override
  Future<DeletedEntries> fetchDeletedEntries() async {
    if (failRead) throw StateError('offline');
    return DeletedEntries(entries, serverUnavailable: serverUnavailable);
  }

  @override
  Future<void> restoreEntry(String entryId) async {
    if (failRestore) throw StateError('offline');
    restored.add(entryId);
    entries = [
      for (final row in entries)
        if (row.id != entryId) row,
    ];
  }
}

Widget _page(EntryBinBridge bridge) => MaterialApp(
  theme: otpandaTheme(),
  home: Scaffold(
    body: RecentlyDeletedPage(
      bridge: bridge,
      now: () => DateTime.fromMillisecondsSinceEpoch(_now, isUtc: true),
    ),
  ),
);

void main() {
  test(
    'the countdown rounds up, never says 0, and expires exactly at the end',
    () {
      final end = DateTime.fromMillisecondsSinceEpoch(_now, isUtc: true);
      expect(
        remainingText(end.add(const Duration(hours: 47)), end),
        '47 hours left',
      );
      // 46 hours and one minute must not read as 46: a row with time left is never
      // shown as more expired than it is.
      expect(
        remainingText(end.add(const Duration(hours: 46, minutes: 1)), end),
        '47 hours left',
      );
      expect(
        remainingText(end.add(const Duration(hours: 1)), end),
        '1 hour left',
      );
      expect(
        remainingText(end.add(const Duration(minutes: 59)), end),
        'Less than an hour left',
      );
      expect(remainingText(end, end), 'Expired');
      expect(
        remainingText(end.subtract(const Duration(minutes: 1)), end),
        'Expired',
      );
    },
  );

  testWidgets(
    'a deleted entry is listed with its countdown and a Restore action',
    (tester) async {
      final bin = _FakeBin(
        entries: [_entry('e1', label: 'GitHub', hoursLeft: 5)],
      );
      await tester.pumpWidget(_page(bin));
      await tester.pumpAndSettle();
      expect(find.text('GitHub'), findsOneWidget);
      expect(find.text('5 hours left'), findsOneWidget);
      expect(
        find.byKey(const Key('recently-deleted-restore-e1')),
        findsOneWidget,
      );
    },
  );

  testWidgets('restoring calls the bridge with that id and drops the row', (
    tester,
  ) async {
    final bin = _FakeBin(
      entries: [
        _entry('e1'),
        _entry('e2', label: 'Bank'),
      ],
    );
    await tester.pumpWidget(_page(bin));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('recently-deleted-restore-e1')));
    await tester.pumpAndSettle();
    expect(bin.restored, ['e1']);
    expect(find.byKey(const Key('recently-deleted-e1')), findsNothing);
    expect(find.byKey(const Key('recently-deleted-e2')), findsOneWidget);
  });

  testWidgets('a failed restore keeps the row and says so', (tester) async {
    final bin = _FakeBin(entries: [_entry('e1')], failRestore: true);
    await tester.pumpWidget(_page(bin));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('recently-deleted-restore-e1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('recently-deleted-e1')), findsOneWidget);
    expect(
      find.text('Could not restore that entry. Try again.'),
      findsOneWidget,
    );
    expect(find.byType(OtpNotice), findsOneWidget);
    expect(bin.restored, isEmpty);
  });

  testWidgets('an empty bin says so, and is not the same as a failed read', (
    tester,
  ) async {
    await tester.pumpWidget(_page(_FakeBin()));
    await tester.pumpAndSettle();
    expect(
      find.text('Nothing is waiting. Deleted entries stay here for 48 hours.'),
      findsOneWidget,
    );
    expect(find.text('Try again'), findsNothing);
  });

  testWidgets(
    'a failed read offers Try again and never claims the bin is empty',
    (tester) async {
      final bin = _FakeBin(failRead: true);
      await tester.pumpWidget(_page(bin));
      await tester.pumpAndSettle();
      expect(
        find.text('Could not load what you deleted. Try again.'),
        findsOneWidget,
      );
      // The app's standard error notice, not a card of this page's own (app#714).
      expect(find.byType(OtpNotice), findsOneWidget);
      expect(
        find.text(
          'Nothing is waiting. Deleted entries stay here for 48 hours.',
        ),
        findsNothing,
      );
      bin.failRead = false;
      bin.entries = [_entry('e1', label: 'Work')];
      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('recently-deleted-error')),
          matching: find.text('Try again'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Work'), findsOneWidget);
    },
  );

  testWidgets(
    'a row whose window ran out while the page was open is not shown',
    (tester) async {
      final bin = _FakeBin(
        entries: [
          _entry('gone', label: 'Old', hoursLeft: -1),
          _entry('live', label: 'New'),
        ],
      );
      await tester.pumpWidget(_page(bin));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('recently-deleted-gone')), findsNothing);
      expect(find.byKey(const Key('recently-deleted-live')), findsOneWidget);
    },
  );

  testWidgets('an entry with no label still shows, so it can be restored', (
    tester,
  ) async {
    final bin = _FakeBin(
      entries: [
        DeletedEntry(
          id: 'e1',
          label: '   ',
          deletedAt: DateTime.fromMillisecondsSinceEpoch(_now, isUtc: true),
          expiresAt: DateTime.fromMillisecondsSinceEpoch(
            _now + 3600000,
            isUtc: true,
          ),
        ),
      ],
    );
    await tester.pumpWidget(_page(bin));
    await tester.pumpAndSettle();
    expect(find.text('Untitled entry'), findsOneWidget);
    expect(
      find.byKey(const Key('recently-deleted-restore-e1')),
      findsOneWidget,
    );
  });

  testWidgets(
    'the countdown moves while the page is open when it is given a tick',
    (tester) async {
      var now = DateTime.fromMillisecondsSinceEpoch(_now, isUtc: true);
      final bin = _FakeBin(entries: [_entry('e1', hoursLeft: 3)]);
      await tester.pumpWidget(
        MaterialApp(
          theme: otpandaTheme(),
          home: Scaffold(
            body: RecentlyDeletedPage(
              bridge: bin,
              now: () => now,
              tickInterval: const Duration(minutes: 1),
            ),
          ),
        ),
      );
      // pump(), not pumpAndSettle(): a periodic timer never settles.
      await tester.pump();
      await tester.pump();
      expect(find.text('3 hours left'), findsOneWidget);
      now = now.add(const Duration(hours: 1));
      await tester.pump(const Duration(minutes: 1));
      expect(find.text('2 hours left'), findsOneWidget);
    },
  );

  testWidgets(
    'a queued delete is listed as waiting to sync and restores offline',
    (tester) async {
      final bin = _FakeBin(
        serverUnavailable: true,
        entries: [
          DeletedEntry(
            id: 'q1',
            label: 'Mail',
            deletedAt: DateTime.fromMillisecondsSinceEpoch(_now, isUtc: true),
            expiresAt: DateTime.fromMillisecondsSinceEpoch(_now, isUtc: true),
            pendingSync: true,
          ),
        ],
      );
      await tester.pumpWidget(_page(bin));
      await tester.pumpAndSettle();
      // No server window yet, so it says what it is waiting for rather than
      // counting down a clock the server has not started (app#715).
      expect(find.text('Waiting to sync'), findsOneWidget);
      expect(
        find.byKey(const Key('recently-deleted-restore-q1')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('recently-deleted-restore-q1')));
      await tester.pumpAndSettle();
      expect(bin.restored, ['q1']);
      expect(find.byKey(const Key('recently-deleted-q1')), findsNothing);
    },
  );

  testWidgets('being offline shows what the device knows, not the error card', (
    tester,
  ) async {
    final bin = _FakeBin(
      serverUnavailable: true,
      entries: [
        DeletedEntry(
          id: 'q1',
          label: 'Mail',
          deletedAt: DateTime.fromMillisecondsSinceEpoch(_now, isUtc: true),
          expiresAt: DateTime.fromMillisecondsSinceEpoch(_now, isUtc: true),
          pendingSync: true,
        ),
      ],
    );
    await tester.pumpWidget(_page(bin));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('recently-deleted-offline')), findsOneWidget);
    expect(find.byKey(const Key('recently-deleted-error')), findsNothing);
    expect(find.text('Try again'), findsNothing);
    expect(find.byKey(const Key('recently-deleted-q1')), findsOneWidget);
  });

  testWidgets(
    'offline with nothing queued says so without claiming the bin is empty',
    (tester) async {
      await tester.pumpWidget(_page(_FakeBin(serverUnavailable: true)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('recently-deleted-offline')), findsOneWidget);
      expect(find.text('Nothing is waiting on this device.'), findsOneWidget);
      expect(
        find.text(
          'Nothing is waiting. Deleted entries stay here for 48 hours.',
        ),
        findsNothing,
      );
      expect(find.byKey(const Key('recently-deleted-error')), findsNothing);
    },
  );

  testWidgets('a queued delete the server already lists is not shown twice', (
    tester,
  ) async {
    final bin = _FakeBin(
      entries: [
        _entry('q1', label: 'Mail'),
        _entry('s2', label: 'Bank'),
      ],
    );
    await tester.pumpWidget(_page(bin));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('recently-deleted-q1')), findsOneWidget);
    expect(find.byKey(const Key('recently-deleted-s2')), findsOneWidget);
  });

  test(
    'the page state is provider-owned and readable without the widget',
    () async {
      // app#669: every rendered value comes from a watched provider, so the
      // screen's state can be read and driven without mounting the page.
      final bin = _FakeBin(entries: [_entry('a1', label: 'Mail')]);
      final container = ProviderContainer(
        overrides: [entryBinBridgeProvider.overrideWithValue(bin)],
      );
      addTearDown(container.dispose);
      expect(container.read(recentlyDeletedProvider).loading, isTrue);
      await container.read(recentlyDeletedProvider.notifier).load();
      final loaded = container.read(recentlyDeletedProvider);
      expect(loaded.loading, isFalse);
      expect(loaded.entries?.single.id, 'a1');
    },
  );

  test(
    'a restore through the controller removes the row and reports it',
    () async {
      final bin = _FakeBin(entries: [_entry('a1'), _entry('b2')]);
      final container = ProviderContainer(
        overrides: [entryBinBridgeProvider.overrideWithValue(bin)],
      );
      addTearDown(container.dispose);
      final controller = container.read(recentlyDeletedProvider.notifier);
      await controller.load();
      final restored = await controller.restore(
        container.read(recentlyDeletedProvider).entries!.first,
      );
      expect(restored, isTrue);
      expect(bin.restored, ['a1']);
      expect(container.read(recentlyDeletedProvider).entries?.single.id, 'b2');
    },
  );

  test('a failed restore leaves the row and says why', () async {
    final bin = _FakeBin(entries: [_entry('a1')], failRestore: true);
    final container = ProviderContainer(
      overrides: [entryBinBridgeProvider.overrideWithValue(bin)],
    );
    addTearDown(container.dispose);
    final controller = container.read(recentlyDeletedProvider.notifier);
    await controller.load();
    final restored = await controller.restore(
      container.read(recentlyDeletedProvider).entries!.single,
    );
    expect(restored, isFalse);
    final state = container.read(recentlyDeletedProvider);
    expect(state.entries?.single.id, 'a1');
    expect(state.restoreError, 'Could not restore that entry. Try again.');
    expect(state.busyId, isNull);
  });
}
