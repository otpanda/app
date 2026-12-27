import 'dart:async';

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

  const DeletedEntry({
    required this.id,
    required this.label,
    required this.deletedAt,
    required this.expiresAt,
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

/// Separate on purpose, like delete and removal: the Recently deleted page is
/// offered only where the bridge can actually list and restore.
abstract interface class EntryBinBridge {
  Future<List<DeletedEntry>> fetchDeletedEntries();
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
  List<DeletedEntry>? _entries;
  Timer? _tick;
  String? _loadError;
  String? _busy;
  String? _restoreError;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
    final interval = widget.tickInterval;
    if (interval != null) {
      // The countdown is the point of the page, so it moves while the page is
      // open instead of only on the next read.
      _tick = Timer.periodic(interval, (_) {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final entries = await widget.bridge.fetchDeletedEntries();
      if (!mounted) return;
      setState(() {
        _entries = entries;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      // A failed read is not an empty bin: saying "nothing is waiting" when the
      // read failed would tell him an entry is gone when it is not.
      setState(() {
        _loadError = 'Could not load what you deleted. Try again.';
        _loading = false;
      });
    }
  }

  Future<void> _restore(DeletedEntry entry) async {
    if (_busy != null) return;
    setState(() {
      _busy = entry.id;
      _restoreError = null;
    });
    try {
      await widget.bridge.restoreEntry(entry.id);
      if (!mounted) return;
      setState(() {
        _entries = [
          for (final row in _entries ?? const <DeletedEntry>[])
            if (row.id != entry.id) row,
        ];
        _busy = null;
      });
      widget.onRestored?.call();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _busy = null;
        _restoreError = 'Could not restore that entry. Try again.';
      });
    }
  }

  Widget _message(BuildContext context, String text, {Widget? action}) => Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(text, textAlign: TextAlign.center),
            if (action != null) ...[const SizedBox(height: 12), action],
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final now = widget.now();
    final entries = _entries ?? const <DeletedEntry>[];
    final visible = [
      for (final entry in entries)
        if (entry.expiresAt.isAfter(now)) entry,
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
          if (_restoreError != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: OtpNotice(
                key: const Key('recently-deleted-restore-error'),
                message: _restoreError!,
                dismiss: OtpNoticeDismiss.persistent,
              ),
            ),
          if (_loading)
            _message(context, 'Loading what you deleted...')
          else if (_loadError != null)
            // The app's standard error notice, not a card of its own: this page had hand-rolled
            // one, which is why it looked unlike every other error in the app (app#714).
            Padding(
              padding: const EdgeInsets.all(16),
              child: OtpNotice(
                key: const Key('recently-deleted-error'),
                message: _loadError!,
                dismiss: OtpNoticeDismiss.persistent,
                actionLabel: 'Try again',
                onAction: _load,
              ),
            )
          else if (visible.isEmpty)
            _message(
              context,
              'Nothing is waiting. Deleted entries stay here for 48 hours.',
            )
          else
            for (final entry in visible)
              ListTile(
                key: Key('recently-deleted-${entry.id}'),
                title: Text(
                  entry.label.trim().isEmpty ? 'Untitled entry' : entry.label,
                ),
                subtitle: Text(remainingText(entry.expiresAt, now)),
                trailing: TextButton(
                  key: Key('recently-deleted-restore-${entry.id}'),
                  onPressed: _busy == null ? () => _restore(entry) : null,
                  child: _busy == entry.id
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Restore'),
                ),
              ),
        ],
      ),
    );
  }
}
