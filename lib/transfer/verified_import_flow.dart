import '../content_width.dart';
import '../otp_notice.dart';

import 'dart:async';

import 'owner_bound_import_coordinator.dart';

import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../native/native_device_routes.dart' show DevicePost;
import '../import_recovery_journal.dart';
import 'batch_import_saver.dart';
import 'import_recovery_presentation.dart';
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
  final _providers = ProviderContainer();
  ImportRecoveryPresentation get _view =>
      _providers.read(importRecoveryPresentation.notifier);
  BatchImportSaver? _saver;
  Timer? _retry;
  String? _noticeOwner, _noticeRecord;
  Object _noticeTicket = Object();

  void _notice(RecoveryNotice notice, {String? owner, String? raw}) {
    _noticeTicket = Object();
    _noticeOwner = owner;
    _noticeRecord = raw;
    _view.notice(notice);
  }

  Future<void> dismissNotice() async {
    if (!mounted) return;
    final j = widget.journal, owner = _noticeOwner, raw = _noticeRecord;
    final ticket = _noticeTicket;
    if (j is ImportResultNoticeJournal && owner != null && raw != null) {
      try {
        await (j as ImportResultNoticeJournal).dismissNotice(owner, raw);
      } catch (_) {
        return;
      }
    }
    if (mounted && identical(ticket, _noticeTicket)) _view.notice(null);
  }

  @override
  void initState() {
    super.initState();
    scheduleMicrotask(_check);
  }

  @override
  void dispose() {
    _retry?.cancel();
    widget.onSaver?.call(null);
    _providers.dispose();
    super.dispose();
  }

  void _blocked(
    String text, [
    OtpNoticeSeverity severity = OtpNoticeSeverity.error,
  ]) {
    _saver = null;
    _view.wait(status: (text: text, severity: severity));
  }

  Future<void> _check() async {
    if (!mounted || !_view.begin()) return;
    final scope = widget;
    Future<bool> active() async {
      if (!mounted) return false;
      final current = await scope.current();
      return mounted && current;
    }

    try {
      if (!await active()) {
        if (mounted) {
          _blocked(
            'Import is paused. Unlock and return to Transfer codes to continue. Nothing has been removed.',
          );
        }
        return;
      }
      final r = await scope.readSession();
      if (!await active()) return;
      if (r.status != 200) throw StateError('session_unavailable');
      final body = jsonDecode(r.body);
      final owner = body is Map ? body['ownerId'] : null;
      if (owner is! String ||
          !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(owner)) {
        throw const FormatException();
      }
      final j = scope.journal;
      if (j is ImportResultNoticeJournal) {
        final raw = await (j as ImportResultNoticeJournal).readNotice(owner);
        if (!await active()) return;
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
            final saved = n['outcome'] == 'saved';
            _notice(
              (
                text: saved
                    ? '$count ${count == 1 ? 'account' : 'accounts'} imported successfully.'
                    : 'That import attempt was not saved.',
                severity: saved
                    ? OtpNoticeSeverity.success
                    : OtpNoticeSeverity.error,
              ),
              owner: owner,
              raw: raw,
            );
          }
        }
      }
      final recovery = ImportRecoveryBarrier(
        journal: scope.journal,
        ownerId: owner,
        deviceId: scope.deviceId,
        // Scope validity still belongs to the caller and the durable barrier.
        current: active,
        recover: scope.coordinator?.recover,
        fence: (b) => scope.post('/v1/manage/totp/batch-outcome', b),
      );
      final result = await recovery.reconcile();
      if (!await active()) return;
      switch (result) {
        case ImportRecovery.nothing:
          final ready =
              scope.coordinator?.bind(recovery) ??
              BatchImportSaver(
                post: scope.post,
                current: active,
                recovery: recovery,
              );
          _saver = ready;
          _view.ready();
          scope.onSaver?.call(ready);
        case ImportRecovery.saved:
        case ImportRecovery.fenced:
          final shown = await scope.journal.read();
          if (!await active()) return;
          final saved = result == ImportRecovery.saved;
          final severity = saved
              ? OtpNoticeSeverity.success
              : OtpNoticeSeverity.error;
          var text = saved
              ? 'Your previous import was saved.'
              : 'That import attempt was not saved.';
          _blocked(text, severity);
          if (saved) {
            try {
              await scope.onSaved?.call();
            } catch (_) {
              text = 'Your previous import was saved, but the accounts list could not refresh.';
              if (mounted) _blocked(text, severity);
            }
          }
          if (!await active()) return;
          if (shown == null || !await recovery.acknowledge(shown)) {
            throw StateError('retire_failed');
          }
          if (!mounted) return;
          _notice((text: text, severity: severity));
          _retry?.cancel();
          _retry = Timer(Duration.zero, _check);
        case ImportRecovery.pending:
          _blocked(
            'Finishing your last import check automatically...',
            OtpNoticeSeverity.info,
          );
          _retry?.cancel();
          _retry = Timer(
            Duration(milliseconds: recovery.retryAfterMs!),
            _check,
          );
        case ImportRecovery.foreign:
          _blocked(
            'This import check belongs to a different signed-in account or device. Return to that account to continue. Nothing has been removed.',
          );
        case ImportRecovery.unknown:
          _blocked(
            'We could not check your last import. New imports are blocked for now. Your record has been kept.',
          );
      }
    } catch (_) {
      if (mounted) {
        _blocked(
          'The import check data could not be read. New imports are blocked. Nothing has been removed.',
        );
      }
    } finally {
      if (mounted) _view.finish();
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _buildRecovery(ref.watch(importRecoveryPresentation)),
    ),
  );

  Widget _buildRecovery(ImportRecoveryView view) {
    final s = view.ready ? _saver : null;
    final notice = view.notice;
    if (s != null) {
      return Column(
        children: [
          if (notice != null)
            ContentWidth(
              child: Padding(
                padding: const EdgeInsets.all(16),
                // Same dismiss as every other banner: the X lives inside the
                // notice, not as a sibling sticking out past the content.
                child: OtpNotice(
                  message: notice.text,
                  severity: notice.severity,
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
                if (!mounted || !identical(_saver, s)) return;
                widget.onSaver?.call(null);
                _saver = null;
                _view.wait();
                await _check();
              },
            ),
          ),
        ],
      );
    }
    final status = view.status;
    if (status == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            OtpNotice(
              message: status.text,
              severity: status.severity,
              dismiss: OtpNoticeDismiss.manual,
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: view.checking ? null : _check,
              child: const Text('Check again'),
            ),
          ],
        ),
      ),
    );
  }
}
