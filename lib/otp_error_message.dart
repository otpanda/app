import 'native/native_device_proof.dart';
import 'native/native_manage_settings.dart';
import 'offline_totp/seed_sync_channel.dart';
import 'recovery_contract.dart';
import 'session_contract.dart';

/// User-facing failures only. Never stringify an unknown exception or include
/// raw server payloads, passkey challenges, account identifiers or key material.
class OtpErrorMessage {
  const OtpErrorMessage(this.message, {this.detail});
  final String message;
  final String? detail;

  static OtpErrorMessage fromError(
    Object error, {
    String fallback = 'Could not complete that request. Try again.',
  }) {
    if (error is StepFailure) return OtpErrorMessage(error.message);
    if (error is RecoveryOutcomeUnknown) {
      return const OtpErrorMessage(
        'The result could not be confirmed. Check the current state before trying again.',
      );
    }
    if (error is RecoveryRefused) {
      return const OtpErrorMessage('The request was not approved.');
    }
    if (error is ClientFailure) {
      return OtpErrorMessage(
        error.status == 401
            ? 'Your session ended. Sign in again.'
            : error.status == 429
            ? 'Too many requests. Wait before trying again.'
            : fallback,
        detail: _status(error.status),
      );
    }
    if (error is ManageFailure) {
      return OtpErrorMessage(
        error.status == 401
            ? 'Your session ended. Sign in again.'
            : error.status == 429
            ? 'Too many requests. Wait before trying again.'
            : fallback,
        detail: _status(error.status),
      );
    }
    if (error is DeviceProofFailure) {
      final message = switch (error.kind) {
        DeviceProofFailureKind.cancelled => 'Device verification was cancelled.',
        DeviceProofFailureKind.lockedOut => 'Device verification is locked. Unlock your device and try again.',
        DeviceProofFailureKind.noSecureLock => 'Set up a secure screen lock to use device verification.',
        DeviceProofFailureKind.temporarilyUnavailable => 'Device verification is temporarily unavailable. Try again later.',
        DeviceProofFailureKind.unsupportedOs => 'Device verification is not available on this device.',
        DeviceProofFailureKind.keyInvalidated || DeviceProofFailureKind.keyMissing => 'This device can no longer verify requests. Use another verification method.',
        DeviceProofFailureKind.expired => 'The verification request expired. Start again.',
        DeviceProofFailureKind.failed => 'Device verification failed. Try again.',
      };
      return OtpErrorMessage(message, detail: 'Device verification: ${error.kind.name}');
    }
    if (error is SeedSyncFailure) {
      return OtpErrorMessage(
        error.kind == SeedSyncFailureKind.unknownOutcome
            ? 'The offline-key update could not be confirmed. Check the current state before trying again.'
            : error.kind == SeedSyncFailureKind.busy
            ? 'An offline-key operation is already in progress. Wait before trying again.'
            : 'The offline-key operation could not be completed. Check offline-key settings before trying again.',
        detail: 'Offline keys: ${error.kind.name}',
      );
    }
    return OtpErrorMessage(fallback);
  }

  static String? _status(int? status) =>
      status != null && status >= 100 && status <= 599
          ? 'HTTP status: $status'
          : null;
}
