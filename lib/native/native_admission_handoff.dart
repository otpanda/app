import 'native_session.dart';

/// The authenticated device that authorized an admission. A normal token
/// refresh is not a new sign-in. A retired or replaced login never revives
/// the work captured here, including a later sign-in on the same device.
final class NativeAdmissionSessionFence {
  NativeAdmissionSessionFence(this.controller)
    : _identity = controller.identityEpoch,
      _device = controller.session?.deviceId;

  final NativeSessionController controller;
  final int _identity;
  final String? _device;

  bool get current =>
      _device != null &&
      controller.identityEpoch == _identity &&
      controller.phase == NativeSessionPhase.signedIn &&
      controller.session?.deviceId == _device;
}

/// Serializes the root's admission and exact binding recheck. Only a real
/// resume or unlock requests a retry while busy; ordinary notifications do
/// not sustain a retry loop. The caller reacquires all fences on that retry.
final class NativeAdmissionQueue {
  bool _busy = false, _retry = false;
  bool get busy => _busy;

  bool tryBegin({bool retryIfBusy = false}) {
    if (_busy) {
      if (retryIfBusy) _retry = true;
      return false;
    }
    _busy = true;
    return true;
  }

  bool finish({required bool leaseInvalidated}) {
    assert(_busy);
    final retry = _retry && leaseInvalidated;
    _retry = _busy = false;
    return retry;
  }
}

/// A negative native reply permits ordinary continuation only while the
/// original caller still owns the work. Cancellation is not a negative reply.
Future<void> runNativeAdmissionHandoff({
  required bool Function() current,
  required Future<bool> Function() resume,
  required Future<void> Function(bool resumed) continueAdmission,
}) async {
  if (!current()) return;
  final resumed = await resume();
  if (!current()) return;
  await continueAdmission(resumed);
}
