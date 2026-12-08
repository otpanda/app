import 'dart:convert';

import '../import_recovery_journal.dart';
import '../native/native_device_routes.dart' show DevicePost;
import '../offline_totp/otp_account.dart';
import 'batch_import_saver.dart';
import 'import_review.dart';

/// One session/lock-epoch coordinator shared by Settings and the add scanner.
/// Every new selection is blocked by any prior journal, including a terminal
/// result not yet acknowledged. Only Settings may present startup recovery.
class OwnerBoundImportCoordinator
    implements RecoverableImportSaver, ImportAcknowledgementSource {
  OwnerBoundImportCoordinator({
    required this.deviceId,
    required this.current,
    required this.readSession,
    required this.post,
    required this.journal,
    this.recover,
    this.offline,
    this.localAdd,
  });

  /// True when the server cannot be reached right now. With [localAdd], an
  /// import then saves on this device and the server part waits in the queue.
  final bool Function()? offline;
  final Future<bool> Function(List<OtpAccount> accounts)? localAdd;
  final String deviceId;
  final Future<bool> Function() current;
  final Future<({int status, String body})> Function() readSession;
  final DevicePost post;
  final ImportJournal journal;
  final ImportFencePost? recover;
  BatchImportSaver? _saver;
  String? _owner;
  bool _preparing = false;
  @override
  bool get atomic => true;
  BatchImportSaver bind(ImportRecoveryBarrier barrier) {
    if (barrier.deviceId != deviceId) throw StateError('identity');
    if (_owner != null && _owner != barrier.ownerId) {
      throw StateError('identity');
    }
    _owner = barrier.ownerId;
    return _saver ??= BatchImportSaver(
      post: post,
      current: current,
      recovery: barrier,
    );
  }

  Future<BatchImportSaver?> _verified() async {
    if (!await current()) return null;
    final r = await readSession();
    if (!await current() || r.status != 200) return null;
    final b = jsonDecode(r.body), owner = b is Map ? b['ownerId'] : null;
    if (owner is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(owner)) {
      return null;
    }
    return bind(
      ImportRecoveryBarrier(
        journal: journal,
        ownerId: owner,
        deviceId: deviceId,
        current: current,
        recover: recover,
        fence: (body) => post('/v1/manage/totp/batch-outcome', body),
      ),
    );
  }

  @override
  Future<ImportSaveOutcome> save(List<OtpAccount> accounts) async {
    if (_preparing) return ImportSaveOutcome.blocked;
    _preparing = true;
    try {
      final first = await _local(accounts);
      if (first != null) return first;
      final saver = await _verified();
      if (saver == null) {
        return await _local(accounts) ?? ImportSaveOutcome.blocked;
      }
      return await saver.save(accounts);
    } catch (_) {
      return await _local(accounts) ?? ImportSaveOutcome.blocked;
    } finally {
      _preparing = false;
    }
  }

  /// The same import, kept on this device while the server cannot be reached.
  /// Null means this path does not apply and the ordinary import runs.
  Future<ImportSaveOutcome?> _local(List<OtpAccount> accounts) async {
    final add = localAdd;
    if (add == null || offline?.call() != true) return null;
    if (accounts.isEmpty || accounts.length > 200) return null;
    try {
      return await add(accounts)
          ? ImportSaveOutcome.saved
          : ImportSaveOutcome.notSaved;
    } catch (_) {
      return ImportSaveOutcome.notSaved;
    }
  }

  @override
  Future<ImportSaveOutcome> reconcile() async {
    try {
      final saver = await _verified();
      return saver == null
          ? ImportSaveOutcome.unknown
          : await saver.reconcile();
    } catch (_) {
      return ImportSaveOutcome.unknown;
    }
  }

  @override
  Future<bool> Function() captureShownAcknowledgement() {
    final ack = _saver?.captureShownAcknowledgement();
    return () async {
      try {
        if (await _verified() == null) return false;
        return ack == null || await ack();
      } catch (_) {
        return false;
      }
    };
  }

  @override
  Future<bool> acknowledgeShown() async {
    try {
      final saver = await _verified();
      return saver != null && await saver.acknowledgeShown();
    } catch (_) {
      return false;
    }
  }
}
