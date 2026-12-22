import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../recovery_contract.dart';

/// Kept by the account host rather than any Settings route. The host's
/// guarded readers and action handlers publish only display data, never
/// session tokens or local authorization decisions.
final settingsSecurity =
    NotifierProvider<SettingsSecurity, SettingsSecurityView>(
      SettingsSecurity.new,
    );

typedef RecoveryIdentity = (int, String?, String?);
typedef RecoveryDisplay = ({RecoveryIdentity identity, RecoveryStatus status});
typedef VerificationDisplay = ({String? owner, bool enabled});

final class SettingsSecurityView {
  const SettingsSecurityView({
    this.status,
    this.loading = false,
    this.failed = false,
    this.verification,
    this.recovery,
    this.pendingChange,
  });

  final Map<String, dynamic>? status;
  final bool loading, failed;
  final VerificationDisplay? verification;
  final RecoveryDisplay? recovery;
  final String? pendingChange;
}

final class SettingsSecurity extends Notifier<SettingsSecurityView> {
  @override
  SettingsSecurityView build() => const SettingsSecurityView();

  void begin() => state = SettingsSecurityView(
    status: state.status,
    loading: true,
    failed: state.failed,
    verification: state.verification,
    recovery: state.recovery,
    pendingChange: state.pendingChange,
  );

  void settle() => state = SettingsSecurityView(
    status: state.status,
    failed: state.failed,
    verification: state.verification,
    recovery: state.recovery,
    pendingChange: state.pendingChange,
  );

  void readFailed() => state = SettingsSecurityView(
    status: state.status,
    loading: state.loading,
    failed: true,
    verification: state.verification,
    recovery: state.recovery,
    pendingChange: state.pendingChange,
  );

  void verified(Map<String, dynamic> payload, String? owner) =>
      state = SettingsSecurityView(
        status: Map.unmodifiable(payload),
        loading: state.loading,
        verification: (owner: owner, enabled: payload['enabled'] as bool),
        recovery: state.recovery,
        pendingChange: state.pendingChange,
      );

  void displayVerification(String owner, bool enabled) =>
      state = SettingsSecurityView(
        status: state.status,
        loading: state.loading,
        failed: state.failed,
        verification: (owner: owner, enabled: enabled),
        recovery: state.recovery,
        pendingChange: state.pendingChange,
      );

  void displayRecovery(RecoveryIdentity identity, RecoveryStatus status) =>
      state = SettingsSecurityView(
        status: state.status,
        loading: state.loading,
        failed: state.failed,
        verification: state.verification,
        recovery: (identity: identity, status: status),
        pendingChange: state.pendingChange,
      );

  void request(String? id) => state = SettingsSecurityView(
    status: state.status,
    loading: state.loading,
    failed: state.failed,
    verification: state.verification,
    recovery: state.recovery,
    pendingChange: id,
  );

  /// Recycle the live read while retaining only the same-scope display value.
  void discardCurrentStatus() => state = SettingsSecurityView(
    loading: state.loading,
    failed: state.failed,
    verification: state.verification,
    recovery: state.recovery,
    pendingChange: state.pendingChange,
  );

  void reset() => state = const SettingsSecurityView();
}
