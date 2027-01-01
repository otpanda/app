import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'otp_notice.dart';

/// An entry waiting in Recently deleted.
///
/// The server keeps it for 48 hours and hands back the two timestamps, so the
/// countdown here is arithmetic on the server's own window rather than a second
/// opinion about when it expires.
@immutable
class DeletedEntry {
  final String id;
  final String label;
  final DateTime deletedAt;
  final DateTime expiresAt;

  /// True while the deletion is still queued on this device and has not
  /// reached the server (app#715). Such a row has no server countdown: it is
  /// waiting for the next sync, and restoring it only has to drop the queued
  /// delete.
  final bool pendingSync;

  const DeletedEntry({
    required this.id,
    required this.label,
    required this.deletedAt,
    required this.expiresAt,
    this.pendingSync = false,
  });

  /// `deletedAt` and `expiresAt` arrive as epoch milliseconds, matching the
  /// rest of the API. A row without a usable clock is skipped by the caller
  /// rather than shown with a made-up countdown.
  static DeletedEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['entryId'];
    final label = raw['label'];
    final deletedAt = raw['deletedAt'];
    final expiresAt = raw['expiresAt'];
    if (id is! String || id.isEmpty || id.length > 256) return null;
    // An empty label is still a real entry: show it rather than dropping a row
    // the owner deleted and cannot then restore.
    if (label is! String || label.length > 120) return null;
    if (deletedAt is! int || expiresAt is! int) return null;
    if (expiresAt <= deletedAt) return null;
    return DeletedEntry(
      id: id,
      label: label.trim().isEmpty ? 'Untitled entry' : label,
      deletedAt: DateTime.fromMillisecondsSinceEpoch(deletedAt, isUtc: true),
      expiresAt: DateTime.fromMillisecondsSinceEpoch(expiresAt, isUtc: true),
    );
  }
}

/// What the page has to show, and whether the server list was actually read.
///
/// A device that cannot reach the server still knows about its own queued
/// deletions, so being offline is not the same as a failed read (app#715): the
/// page shows the rows it has and says the server list was not reached, instead
/// of claiming nothing is waiting or showing the error card.
@immutable
class DeletedEntries {
  final List<DeletedEntry> rows;

  /// True when the server's bin could not be read on this attempt. The rows
  /// then come from this device alone.
  final bool serverUnavailable;

  const DeletedEntries(this.rows, {this.serverUnavailable = false});
}

/// Separate on purpose, like delete and removal: the Recently deleted page is
/// offered only where the bridge can actually list and restore.
abstract interface class EntryBinBridge {
  Future<DeletedEntries> fetchDeletedEntries();
  Future<void> restoreEntry(String entryId);
}

/// The row's countdown. Rounded up, because "1 hour left" must never mean
/// "already gone", and the last hour is stated plainly instead of as 0.
String remainingText(DateTime expiresAt, DateTime now) {
  final left = expiresAt.difference(now);
  if (left <= Duration.zero) return 'Expired';
  if (left < const Duration(hours: 1)) return 'Less than an hour left';
  final hours = (left.inMinutes / 60).ceil();
  return hours == 1 ? '1 hour left' : '$hours hours left';
}

/// The bridge this page reads and restores through. The page overrides it with
/// the one its caller supplies, so nothing below reaches for a global.
final entryBinBridgeProvider = Provider<EntryBinBridge>(
  (ref) => throw StateError('Missing entry bin bridge'),
);

/// Everything the page renders. Riverpod owns it, so a rebuild of the page's
/// parent can neither restart nor duplicate the screen's state (app#669).
@immutable
class RecentlyDeletedState {
  const RecentlyDeletedState({
    this.entries,
    this.loading = true,
    this.loadError,
    this.busyId,
    this.restoreError,
    this.serverUnavailable = false,
  });

  final List<DeletedEntry>? entries;
  final bool loading;
  final String? loadError;
  final String? busyId;
  final String? restoreError;

  /// The server's bin could not be read on the last load. The rows shown are
  /// then what this device knows, not what the server holds.
  final bool serverUnavailable;
}

final recentlyDeletedProvider =
    NotifierProvider<RecentlyDeletedController, RecentlyDeletedState>(
      RecentlyDeletedController.new,
    );

class RecentlyDeletedController extends Notifier<RecentlyDeletedState> {
  @override
  RecentlyDeletedState build() {
    // The page shows its loading state from the first frame, then reads once.
    Future<void>.microtask(load);
    return const RecentlyDeletedState();
  }

  Future<void> load() async {
    state = RecentlyDeletedState(entries: state.entries, loading: true);
    try {
      final result = await ref
          .read(entryBinBridgeProvider)
          .fetchDeletedEntries();
      state = RecentlyDeletedState(
        entries: result.rows,
        loading: false,
        serverUnavailable: result.serverUnavailable,
      );
    } catch (_) {
      // A failed read is not an empty bin: saying "nothing is waiting" when the
      // read failed would tell him an entry is gone when it is not.
      state = const RecentlyDeletedState(
        loading: false,
        loadError: 'Could not load what you deleted. Try again.',
      );
    }
  }

  /// Restores one entry. True when the server took it, so the page can tell its
  /// caller to refresh the list behind it.
  Future<bool> restore(DeletedEntry entry) async {
    if (state.busyId != null) return false;
    state = RecentlyDeletedState(
      entries: state.entries,
      loading: false,
      serverUnavailable: state.serverUnavailable,
      busyId: entry.id,
    );
    try {
      await ref.read(entryBinBridgeProvider).restoreEntry(entry.id);
      state = RecentlyDeletedState(
        entries: [
          for (final row in state.entries ?? const <DeletedEntry>[])
            if (row.id != entry.id) row,
        ],
        loading: false,
        serverUnavailable: state.serverUnavailable,
      );
      return true;
    } catch (_) {
      state = RecentlyDeletedState(
        entries: state.entries,
        loading: false,
        serverUnavailable: state.serverUnavailable,
        restoreError: 'Could not restore that entry. Try again.',
      );
      return false;
    }
  }
}

/// Bumped while the page is open so the countdown redraws without the page
/// keeping its own copy of the rows.
final recentlyDeletedTickProvider = NotifierProvider<RecentlyDeletedTick, int>(
  RecentlyDeletedTick.new,
);

class RecentlyDeletedTick extends Notifier<int> {
  @override
  int build() => 0;

  void bump() => state = state + 1;
}

/// Settings > Recently deleted: what was deleted in the last 48 hours, with a
/// countdown and Restore. No delete-permanently action: that is not offered
/// anywhere in the product.
class RecentlyDeletedPage extends StatefulWidget {
  final EntryBinBridge bridge;
  final DateTime Function() now;

  /// Called after a restore succeeds, so the entry is back in the list the owner
  /// is looking at rather than only after the next pull.
  final VoidCallback? onRestored;

  /// How often the countdown redraws while the page is open. Null means never,
  /// which keeps the widget tests deterministic: a periodic timer would make
  /// every pumpAndSettle on this page wait for a clock that never stops moving.
  final Duration? tickInterval;

  const RecentlyDeletedPage({
    required this.bridge,
    this.now = _wallClock,
    this.onRestored,
    this.tickInterval,
    super.key,
  });

  static DateTime _wallClock() => DateTime.now().toUtc();

  @override
  State<RecentlyDeletedPage> createState() => _RecentlyDeletedPageState();
}

class _RecentlyDeletedPageState extends State<RecentlyDeletedPage> {
  /// Page-scoped, so the state lives exactly as long as this screen does.
  late final ProviderContainer _container = ProviderContainer(
    overrides: [entryBinBridgeProvider.overrideWithValue(widget.bridge)],
  );

  @override
  void didUpdateWidget(RecentlyDeletedPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.bridge, widget.bridge)) {
      _container.updateOverrides([
        entryBinBridgeProvider.overrideWithValue(widget.bridge),
      ]);
    }
  }

  @override
  void dispose() {
    _container.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _container,
    child: _RecentlyDeletedView(
      now: widget.now,
      onRestored: widget.onRestored,
      tickInterval: widget.tickInterval,
    ),
  );
}

class _RecentlyDeletedView extends ConsumerStatefulWidget {
  const _RecentlyDeletedView({
    required this.now,
    this.onRestored,
    this.tickInterval,
  });

  final DateTime Function() now;
  final VoidCallback? onRestored;
  final Duration? tickInterval;

  @override
  ConsumerState<_RecentlyDeletedView> createState() =>
      _RecentlyDeletedViewState();
}

class _RecentlyDeletedViewState extends ConsumerState<_RecentlyDeletedView> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    final interval = widget.tickInterval;
    if (interval != null) {
      // The countdown is the point of the page, so it moves while the page is
      // open instead of only on the next read.
      _tick = Timer.periodic(interval, (_) {
        if (mounted) ref.read(recentlyDeletedTickProvider.notifier).bump();
      });
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _restore(DeletedEntry entry) async {
    final restored = await ref
        .read(recentlyDeletedProvider.notifier)
        .restore(entry);
    if (restored) widget.onRestored?.call();
  }

  Widget _message(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.all(24),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [Text(text, textAlign: TextAlign.center)],
    ),
  );

  @override
  Widget build(BuildContext context) {
    // Watch the tick so the countdown redraws; the rows stay in the provider.
    ref.watch(recentlyDeletedTickProvider);
    final state = ref.watch(recentlyDeletedProvider);
    final now = widget.now();
    final entries = state.entries ?? const <DeletedEntry>[];
    final visible = [
      for (final entry in entries)
        // A queued deletion has no server window yet, so it never expires here:
        // it waits until it syncs, and until then it stays restorable offline.
        if (entry.pendingSync || entry.expiresAt.isAfter(now)) entry,
    ];
    return Card(
      elevation: 0,
      color: Theme.of(context).colorScheme.surface,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: Theme.of(context).dividerColor),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (state.restoreError != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: OtpNotice(
                key: const Key('recently-deleted-restore-error'),
                message: state.restoreError!,
                dismiss: OtpNoticeDismiss.persistent,
              ),
            ),
          if (state.serverUnavailable && !state.loading)
            // Being offline is not a failure here: this device still knows what
            // it deleted itself, so it says so plainly instead of showing the
            // error card (app#715).
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: OtpNotice(
                key: const Key('recently-deleted-offline'),
                message:
                    'No connection. Showing what this device knows; the rest '
                    'appears when it reconnects.',
                dismiss: OtpNoticeDismiss.persistent,
              ),
            ),
          if (state.loading)
            _message(context, 'Loading what you deleted...')
          else if (state.loadError != null)
            // The app's standard error notice, not a card of its own: this page had hand-rolled
            // one, which is why it looked unlike every other error in the app (app#714).
            Padding(
              padding: const EdgeInsets.all(16),
              child: OtpNotice(
                key: const Key('recently-deleted-error'),
                message: state.loadError!,
                dismiss: OtpNoticeDismiss.persistent,
                actionLabel: 'Try again',
                onAction: () =>
                    ref.read(recentlyDeletedProvider.notifier).load(),
              ),
            )
          else if (visible.isEmpty)
            _message(
              context,
              state.serverUnavailable
                  ? 'Nothing is waiting on this device.'
                  : 'Nothing is waiting. Deleted entries stay here for 48 '
                        'hours.',
            )
          else
            for (final entry in visible)
              ListTile(
                key: Key('recently-deleted-${entry.id}'),
                title: Text(
                  entry.label.trim().isEmpty ? 'Untitled entry' : entry.label,
                ),
                subtitle: Text(
                  entry.pendingSync
                      ? 'Waiting to sync'
                      : remainingText(entry.expiresAt, now),
                ),
                trailing: TextButton.icon(
                  key: Key('recently-deleted-restore-${entry.id}'),
                  onPressed: state.busyId == null
                      ? () => _restore(entry)
                      : null,
                  // An undo arrow, because restoring puts the entry back where it
                  // was rather than opening something new.
                  icon: state.busyId == entry.id
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.undo, size: 18),
                  label: const Text('Restore'),
                ),
              ),
        ],
      ),
    );
  }
}
