/// Waits for the offline owner binding that proves a completed empty setup.
///
/// The durable enrollment confirmation is written before the owner projection
/// that proves it is bound: binding runs as its own asynchronous read after
/// admission. Verifying the setup before that read lands reports a finished
/// setup as unconfirmed. This waits for the existing read and re-checks the
/// caller's own predicate. It never treats a stale or unavailable binding as
/// proof, and it stops as soon as the attempt is no longer current.
class OfflineSetupBinding {
  OfflineSetupBinding({
    required this.verified,
    required this.observe,
    required this.current,
    this.attempts = 60,
    this.step = const Duration(milliseconds: 50),
  }) : assert(attempts > 0);

  /// The caller's full verification predicate. Every ownership, confirmation,
  /// enabled-state, erase-state and empty-workspace term stays in it.
  final bool Function() verified;

  /// Requests the existing guarded binding read. This does not weaken it; it
  /// only makes sure the read has run for this attempt.
  final Future<void> Function() observe;

  /// Whether this setup attempt is still current.
  final bool Function() current;

  /// Bounded attempts, so an unavailable binding ends closed rather than open.
  final int attempts;

  final Duration step;

  /// True only while [verified] holds and [current] still does. A binding that
  /// stays stale, unavailable or superseded returns false.
  Future<bool> settle() async {
    for (var attempt = 0; attempt < attempts; attempt++) {
      if (!current()) return false;
      if (verified() && current()) return true;
      await observe();
      if (!current()) return false;
      if (verified() && current()) return true;
      await Future<void>.delayed(step);
    }
    return current() && verified() && current();
  }
}
