import '../content_width.dart';
import '../otp_notice.dart';

import 'dart:async';

import 'owner_bound_import_coordinator.dart';

import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../native/native_device_routes.dart' show DevicePost;
import '../import_recovery_journal.dart';
import 'batch_import_saver.dart';
import 'transfer_flow.dart';

/// Inactive composition component. The root must retire it and its saver on
/// session, lock-generation or foreground changes. It never owns offline keys.
class VerifiedImportFlow extends StatefulWidget {
  const VerifiedImportFlow({
    super.key,
    required this.deviceId,
    required this.current,
    required this.readSession,
    required this.post,
    required this.journal,
    this.readFile,
    this.existing = const {},
    this.onSaved,
    this.onSaver,
    this.coordinator,
    this.exportPage,
    this.onInvite,
  });
  final String deviceId;
  final Future<void> Function(String)? onInvite;
  final Widget? exportPage;
  final OwnerBoundImportCoordinator? coordinator;
  final Set<(String?, String)> existing;
  final Future<bool> Function() current;
  final Future<({int status, String body})> Function() readSession;
  final DevicePost post;
  final ImportJournal journal;
  final Future<String?> Function()? readFile;
  final Future<void> Function()? onSaved;
  final void Function(BatchImportSaver?)? onSaver;
  @override
  State<VerifiedImportFlow> createState() => _VerifiedImportFlowState();
}

class _VerifiedImportFlowState extends State<VerifiedImportFlow> {
  BatchImportSaver? saver;
  // Empty until the first check reports: the page shows a spinner, never a
  // card, so a loading state cannot look like an error.
  String message = '';
  bool checking = false, terminal = false;
  OtpNoticeSeverity messageSeverity = OtpNoticeSeverity.info;
  ImportAttempt? shown;
  ImportRecoveryBarrier? barrier;
  Timer? retry;
  String notice = '';
  OtpNoticeSeverity noticeSeverity = OtpNoticeSeverity.info;
  String? noticeOwner, noticeRecord;
  Future<void> dismissNotice() async {
    final j = widget.journal, o = noticeOwner, r = noticeRecord;
    if (j is ImportResultNoticeJournal && o != null && r != null) {
      try {
        await (j as ImportResultNoticeJournal).dismissNotice(o, r);
      } catch (_) {
        return;
      }
    }
    if (mounted) setState(() => notice = '');
  }

  @override
  void initState() {
    super.initState();
    _check();
  }

  @override
  void dispose() {
    retry?.cancel();
    widget.onSaver?.call(null);
    super.dispose();
  }

  Future<void> _check() async {
    if (checking) return;
    checking = true;
    try {
      if (!await widget.current()) {
        if (mounted) {
          setState(() {
            messageSeverity = OtpNoticeSeverity.error;
            message = 'Import is paused. Unlock and return to Transfer codes to continue. Nothing has been removed.';
          });
        }
        return;
      }
      final r = await widget.readSession();
      if (!mounted || !await widget.current()) return;
      if (r.status != 200) throw StateError('session_unavailable');
      final body = jsonDecode(r.body);
      final owner = body is Map ? body['ownerId'] : null;
      if (owner is! String ||
          !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(owner)) {
        throw const FormatException();
      }
      final j = widget.journal;
      if (j is ImportResultNoticeJournal) {
        final raw = await (j as ImportResultNoticeJournal).readNotice(owner);
        if (!mounted || !await widget.current()) return;
        if (raw != null) {
          final n = jsonDecode(raw);
          final count = n is Map ? n['count'] : null;
          if (n is Map &&
              n['ownerId'] == owner &&
              n['v'] == 1 &&
              ['saved', 'fenced'].contains(n['outcome']) &&
              count is int &&
              count >= 1 &&
              count <= 200) {
            noticeOwner = owner;
            noticeRecord = raw;
            // A not-saved import is a failed action: error, not warning.
            noticeSeverity = n['outcome'] == 'saved'
                ? OtpNoticeSeverity.success
                : OtpNoticeSeverity.error;
            // The stored notice also serves a fresh import's return to this
            // page, so name the count. The recovery path below keeps its own
            // "previous import" wording, where "previous" is accurate.
            notice = n['outcome'] == 'saved'
                ? '$count ${count == 1 ? 'account' : 'accounts'} imported successfully.'
                : 'That import attempt was not saved.';
          }
        }
      }
      final recovery = ImportRecoveryBarrier(
        journal: widget.journal,
        ownerId: owner,
        deviceId: widget.deviceId,
        current: widget.current,
        recover: widget.coordinator?.recover,
        fence: (b) => widget.post('/v1/manage/totp/batch-outcome', b),
      );
      barrier = recovery;
      final result = await recovery.reconcile();
      if (!mounted || !await widget.current()) return;
      switch (result) {
        case ImportRecovery.nothing:
          final ready =
              widget.coordinator?.bind(recovery) ??
              BatchImportSaver(
                post: widget.post,
                current: widget.current,
                recovery: recovery,
              );
          setState(() {
            saver = ready;
            message = '';
            terminal = false;
          });
          widget.onSaver?.call(ready);
        case ImportRecovery.saved:
          shown = await widget.journal.read();
          setState(() {
            messageSeverity = OtpNoticeSeverity.success;
            message = 'Your previous import was saved.';
            terminal = true;
            saver = null;
          });
          try {
            await widget.onSaved?.call();
          } catch (_) {
            if (mounted) {
              setState(
                () => message = 'Your previous import was saved, but the accounts list could not refresh.',
              );
            }
          }
        case ImportRecovery.fenced:
          shown = await widget.journal.read();
          setState(() {
            messageSeverity = OtpNoticeSeverity.error;
            message = 'That import attempt was not saved.';
            terminal = true;
            saver = null;
          });
        case ImportRecovery.pending:
          setState(() {
            messageSeverity = OtpNoticeSeverity.info;
            message = 'Finishing your last import check automatically...';
            saver = null;
            terminal = false;
          });
          retry?.cancel();
          retry = Timer(Duration(milliseconds: recovery.retryAfterMs!), _check);
        case ImportRecovery.foreign:
          setState(() {
            messageSeverity = OtpNoticeSeverity.error;
            message = 'This import check belongs to a different signed-in account or device. Return to that account to continue. Nothing has been removed.';
            terminal = false;
            saver = null;
          });
        case ImportRecovery.unknown:
          setState(() {
            messageSeverity = OtpNoticeSeverity.error;
            message = 'We could not check your last import. New imports are blocked for now. Your record has been kept.';
            terminal = false;
            saver = null;
          });
      }
      if (terminal) {
        final rec = shown;
        if (rec == null || !await recovery.acknowledge(rec)) {
          throw StateError('retire_failed');
        }
        notice = message;
        noticeSeverity = messageSeverity;
        retry?.cancel();
        retry = Timer(Duration.zero, _check);
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          messageSeverity = OtpNoticeSeverity.error;
          message = 'The import check data could not be read. New imports are blocked. Nothing has been removed.';
          saver = null;
          terminal = false;
        });
      }
    } finally {
      checking = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = saver;
    if (s != null) {
      return Column(
        children: [
          if (notice.isNotEmpty)
            ContentWidth(
              child: Padding(
                padding: const EdgeInsets.all(16),
                // Same dismiss as every other banner: the X lives inside the
                // notice, not as a sibling sticking out past the content.
                child: OtpNotice(
                  message: notice,
                  severity: noticeSeverity,
                  dismiss: OtpNoticeDismiss.manual,
                  onDismiss: dismissNotice,
                ),
              ),
            ),
          Expanded(
            child: TransferFlow(
              saver: s,
              onInvite: widget.onInvite,
              exportPage: widget.exportPage,
              existing: widget.existing,
              readFile: widget.readFile,
              onSaved: widget.onSaved,
              onReviewClosed: () async {
                widget.onSaver?.call(null);
                if (mounted) setState(() => saver = null);
                await _check();
              },
            ),
          ),
        ],
      );
    }
    if (message.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            OtpNotice(
              message: message,
              severity: messageSeverity,
              dismiss: OtpNoticeDismiss.manual,
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: checking ? null : _check,
              child: const Text('Check again'),
            ),
          ],
        ),
      ),
    );
  }
}
