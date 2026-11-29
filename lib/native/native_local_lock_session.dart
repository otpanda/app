/// Decides when a session observation must drop the current local-lock grant.
///
/// The first session this process learns about is the baseline, not a change.
/// A cold start always begins locked, and the session usually restores a moment
/// after the lock screen appears (or while its prompt is open). Treating that
/// first sighting as a change relocks the app, starts a second prompt, and
/// discards the result of the first one. Only a known session being replaced
/// by another one, or ending, counts.
class NativeLocalLockSessionBoundary {
  String? _deviceId;

  bool update(String? deviceId, {bool signedOut = false}) {
    if (deviceId == null && !signedOut) return false;
    if (deviceId == _deviceId) return false;
    final previous = _deviceId;
    _deviceId = deviceId;
    // null -> device: first sighting (cold start restore or a fresh sign-in).
    // The app is already locked or already unlocked for this user; nothing to drop.
    return previous != null;
  }
}
