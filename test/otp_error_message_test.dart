import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/otp_error_message.dart';
import 'package:otpanda_client/otp_notice.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/recovery_contract.dart';
import 'package:otpanda_client/native/native_manage_settings.dart';
import 'package:otpanda_client/native/native_device_proof.dart';
import 'package:otpanda_client/offline_totp/seed_sync_channel.dart';

class _PrivateFailure implements Exception {
  @override
  String toString() => 'secret-token-do-not-display';
}

void main() {
  test('unknown exceptions never leak their string or raw payload', () {
    final mapped = OtpErrorMessage.fromError(_PrivateFailure());
    expect(mapped.message, 'Could not complete that request. Try again.');
    expect(mapped.detail, isNull);
    expect(OtpErrorMessage.fromError(_PrivateFailure(), fallback: 'Could not load accounts.').message,
        'Could not load accounts.');
  });
  test('step messages and uncertain outcome remain honest', () {
    expect(OtpErrorMessage.fromError(const StepFailure('Passkey check failed.')).message,
        'Passkey check failed.');
    expect(OtpErrorMessage.fromError(const RecoveryOutcomeUnknown()).message,
        contains('Check the current state'));
  });
  test('client and manage failures share safe status mapping', () {
    for (final error in [const ClientFailure(401), const ManageFailure(401, 'secret-server-payload')]) {
      final mapped = OtpErrorMessage.fromError(error);
      expect(mapped.message, 'Your session ended. Sign in again.');
      expect(mapped.detail, 'HTTP status: 401');
    }
    expect(OtpErrorMessage.fromError(const ClientFailure(429)).message, contains('Wait'));
    expect(OtpErrorMessage.fromError(const ManageFailure(0)).detail, isNull);
    expect(OtpErrorMessage.fromError(const ClientFailure(999)).detail, isNull);
  });
  test('all device and seed failures have bounded messages and details', () {
    for (final kind in DeviceProofFailureKind.values) {
      final mapped = OtpErrorMessage.fromError(DeviceProofFailure(kind));
      expect(mapped.message, isNotEmpty);
      expect(mapped.detail, 'Device verification: ${kind.name}');
    }
    for (final kind in SeedSyncFailureKind.values) {
      final mapped = OtpErrorMessage.fromError(SeedSyncFailure(kind));
      expect(mapped.message, isNotEmpty);
      expect(mapped.detail, 'Offline keys: ${kind.name}');
    }
    expect(OtpErrorMessage.fromError(const SeedSyncFailure(SeedSyncFailureKind.unknownOutcome)).message,
        contains('Check the current state'));
  });
  test('notice factory uses shared mapping and sticky error default', () {
    final notice = OtpNotice.fromError(const ClientFailure(401));
    expect(notice.message, 'Your session ended. Sign in again.');
    expect(notice.detail, 'HTTP status: 401');
    expect(notice.severity, OtpNoticeSeverity.error);
    expect(notice.effectiveDismiss, OtpNoticeDismiss.manual);
  });
}
