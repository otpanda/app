import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'browser_session_contract.dart';
import 'otp_notice.dart';

typedef AuthEntryNotice = ({String message, OtpNoticeSeverity severity});
typedef AuthEntryView = ({
  bool emailOpen,
  bool remember,
  bool googleCodeSent,
  String? action,
  AuthEntryNotice? notice,
  int bridgeRevision,
});

typedef AuthBridgeView = ({
  bool googlePending,
  bool protectionPasskeyAvailable,
  String Function()? readApprovalLabel,
});

/// Read-only, frame-bound bridge metadata. An approval label, when allowed to
/// render, is sampled at the widget and is not retained in provider state.
final authBridgePresentation = Provider.autoDispose
    .family<
      AuthBridgeView,
      ({BrowserSessionBridge bridge, Object frame, String status})
    >((ref, scope) {
      final Object bridge = scope.bridge;
      return (
        googlePending:
            bridge is AuthProgressBridge &&
            bridge.authPendingAction == 'google',
        protectionPasskeyAvailable:
            bridge is! ProtectionPasskeyCapability ||
            bridge.protectionPasskeyAvailable,
        readApprovalLabel:
            scope.status == 'extra-verification' && bridge is AuthEntryBridge
            ? () => bridge.pendingLabel
            : null,
      );
    });

final authEntryPresentation =
    NotifierProvider<AuthEntryPresentation, AuthEntryView>(
      AuthEntryPresentation.new,
    );

/// Controls for one sign-in screen and one bridge. Credentials, auth outcomes
/// and permission to call the bridge do not come from this provider.
final class AuthEntryPresentation extends Notifier<AuthEntryView> {
  @override
  AuthEntryView build() => (
    emailOpen: false,
    remember: true,
    googleCodeSent: false,
    action: null,
    notice: null,
    bridgeRevision: 0,
  );

  void emailForm(bool open) => _update(emailOpen: open);
  void remember(bool value) => _update(remember: value);
  void googleCodeSent() => _update(googleCodeSent: true);

  bool start(String action) {
    if (state.action != null) return false;
    _update(action: action);
    return true;
  }

  void finish() => _update(clearAction: true);

  void say(
    String text, {
    OtpNoticeSeverity severity = OtpNoticeSeverity.error,
  }) => _update(notice: (message: text, severity: severity));

  void clearNotice() => _update(clearNotice: true);
  void bridgeChanged() => _update(bridgeRevision: state.bridgeRevision + 1);

  void _update({
    bool? emailOpen,
    bool? remember,
    bool? googleCodeSent,
    String? action,
    bool clearAction = false,
    AuthEntryNotice? notice,
    bool clearNotice = false,
    int? bridgeRevision,
  }) => state = (
    emailOpen: emailOpen ?? state.emailOpen,
    remember: remember ?? state.remember,
    googleCodeSent: googleCodeSent ?? state.googleCodeSent,
    action: clearAction ? null : action ?? state.action,
    notice: clearNotice ? null : notice ?? state.notice,
    bridgeRevision: bridgeRevision ?? state.bridgeRevision,
  );
}
