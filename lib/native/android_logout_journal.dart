import 'package:flutter/services.dart';

import 'native_auth.dart';
import 'native_logout_recovery.dart';
import 'native_workspace_admission.dart';

/// Narrow draft bridge to the existing Android admission/seed worker. It
/// cannot erase storage or clear a receipt until the native terminal route
/// exists. No production root constructs it yet.
final class AndroidProtectedLogoutJournalCell
    implements ProtectedLogoutJournalCell {
  const AndroidProtectedLogoutJournalCell([
    this._channel = const MethodChannel('app.otpanda/logout-recovery'),
  ]) : _preparationTicket = null;

  const AndroidProtectedLogoutJournalCell.forLivePreparation(
    this._preparationTicket,
  ) : _channel = const MethodChannel('app.otpanda/logout-recovery');

  final MethodChannel _channel;
  final String? _preparationTicket;

  Future<LogoutWorkspace> capture(
    NativeWorkspaceScope scope,
    String expectedDevice,
  ) async {
    final reply = await _channel.invokeMethod<Object?>('logoutCapture', {
      'owner': scope.owner,
      'install': scope.install,
      'epoch': scope.epoch,
      'device': expectedDevice,
    });
    if (reply is! Map ||
        reply.length != 7 ||
        reply['owner'] != scope.owner ||
        reply['install'] != scope.install ||
        reply['epoch'] != scope.epoch ||
        reply['device'] != expectedDevice) {
      throw const FormatException('Invalid native sign-out scope');
    }
    final incarnation = reply['incarnation'],
        key = reply['renewalFingerprint'],
        seed = reply['seedKeyId'];
    if (incarnation is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{22,64}$').hasMatch(incarnation) ||
        key is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(key) ||
        !reply.containsKey('seedKeyId') ||
        (seed != null &&
            (seed is! String || !RegExp(r'^[0-9a-f]{32}$').hasMatch(seed)))) {
      throw const FormatException('Invalid native sign-out scope');
    }
    return (
      owner: scope.owner,
      install: scope.install,
      device: expectedDevice,
      epoch: scope.epoch,
      incarnation: incarnation,
      renewalFingerprint: key,
      seedKeyId: seed as String?,
    );
  }

  @override
  Future<String?> read() async {
    final raw = await _channel.invokeMethod<Object?>(
      'logoutRead',
      const <String, Object?>{},
    );
    if (raw == null || raw is String) return raw as String?;
    throw const FormatException('Invalid native sign-out journal response');
  }

  @override
  Future<bool> compareAndSwap(String? expected, String? replacement) async {
    final result = await _channel.invokeMethod<Object?>(
      'logoutCompareAndSwap',
      {
        'expected': expected,
        'replacement': replacement,
        if (expected == null && _preparationTicket != null)
          'ticket': _preparationTicket,
      },
    );
    if (result is bool) return result;
    throw const FormatException('Invalid native sign-out journal response');
  }
}

/// Captures and signs the authenticated old scope before any request leaves.
/// The protected worker compares the same scope and original credentials
/// again before accepting this prepared record. Does not erase or send.
Future<LogoutJournalEntry> prepareAndroidLogoutJournalEntry({
  required NativeAuth auth,
  required AndroidProtectedLogoutJournalCell cell,
  required NativeWorkspaceScope scope,
  required String expectedDevice,
  required Future<String> Function(String device) currentFingerprint,
  bool Function()? current,
}) async {
  final captured = await cell.capture(scope, expectedDevice);
  final signed = await auth.prepareLogoutReplayWithCredential(
    captured.device,
    captured.renewalFingerprint,
    currentFingerprint,
    current: current,
  );
  return LogoutJournalEntry.prepared(captured, signed);
}

/// Federates the already scoped native worker and the old Flutter writer.
/// Only installed qualification opts into this path; all native steps
/// re-read the same confirmed journal, not authority carried by the caller.
final class AndroidLogoutRecoveryCleanup
    implements NativeConfirmedLogoutCleanup {
  const AndroidLogoutRecoveryCleanup({required this.closeOldWriter})
    : _recovery = const MethodChannel('app.otpanda/logout-recovery'),
      _credentials = const MethodChannel('app.otpanda/native');

  final MethodChannel _recovery, _credentials;
  final Future<bool> Function(LogoutWorkspace expected) closeOldWriter;

  Future<bool> coldWriterAbsent(LogoutWorkspace old) =>
      _step('logoutColdWriterAbsent', old, null);

  Future<bool> canStartExplicitSuccessor(
    String owner,
    String serverSession,
  ) async =>
      await _recovery.invokeMethod<Object?>('logoutCanStartExplicitSuccessor', {
        'owner': owner,
        'session': serverSession,
      }) ==
      true;

  Future<bool> explicitSuccessor({
    required String owner,
    required String serverSession,
    required bool stage,
  }) async =>
      await _recovery.invokeMethod<Object?>(
        stage
            ? 'logoutStageExplicitSuccessor'
            : 'logoutPreflightExplicitSuccessor',
        {'owner': owner, 'session': serverSession},
      ) ==
      true;

  Future<bool> grantedSuccessor({
    required String owner,
    required String serverSession,
    required bool stage,
  }) async =>
      await _recovery.invokeMethod<Object?>(
        stage ? 'logoutStageGrantSuccessor' : 'logoutPreflightGrantSuccessor',
        {'owner': owner, 'session': serverSession},
      ) ==
      true;

  Future<bool> beginWorkspaceAccess() async =>
      await _recovery.invokeMethod<Object?>(
        'logoutStartWorkspaceAccess',
        const <String, Object?>{},
      ) ==
      true;

  Future<bool> _step(String name, LogoutWorkspace old, String? ticket) async =>
      await _recovery.invokeMethod<Object?>(name, {
        'incarnation': old.incarnation,
        'ticket': ?ticket,
      }) ==
      true;

  @override
  Future<LogoutCleanupStep> denyThenEraseExact(LogoutWorkspace expected) =>
      denyThenEraseWithRegistration(expected, null);

  Future<LogoutCleanupStep> denyThenEraseWithRegistration(
    LogoutWorkspace expected,
    String? ticket,
  ) async {
    final denied = await _recovery.invokeMethod<Object?>('logoutDeny', {
      'incarnation': expected.incarnation,
      'ticket': ?ticket,
    });
    if (denied != true) return LogoutCleanupStep.pending;
    if (!await _step('logoutFenceWrappingWorker', expected, ticket)) {
      return LogoutCleanupStep.pending;
    }
    if (!await closeOldWriter(expected)) return LogoutCleanupStep.pending;
    return await _step('logoutRemoveAfterWriterClose', expected, ticket)
        ? LogoutCleanupStep.complete
        : LogoutCleanupStep.pending;
  }

  @override
  Future<LogoutCleanupStep> finishCredentialsExact(LogoutWorkspace expected) =>
      finishCredentialsWithRegistration(expected, null);

  Future<LogoutCleanupStep> finishCredentialsWithRegistration(
    LogoutWorkspace expected,
    String? ticket,
  ) async {
    final answer = await _credentials.invokeMethod<Object?>(
      'logoutFinishCredentialAfterStorage',
      {'incarnation': expected.incarnation, 'ticket': ?ticket},
    );
    return switch (answer) {
      'complete' => LogoutCleanupStep.complete,
      'superseded' => LogoutCleanupStep.superseded,
      _ => LogoutCleanupStep.pending,
    };
  }
}
