/// Who may end the user's setup request.
///
/// The user asks for a setup by tapping the switch, and a code pull may finish
/// at any moment, including one that was already running when they tapped. Only
/// the pull that is the answer to that request may drop it: either it took the
/// request and never announced a setup (so the setup cannot run), or the request
/// was made while it was running and it took nothing.
///
/// A pull that was already in flight at the tap is not the answer to anything
/// and must leave the request alone. Dropping it there is what made a manual
/// enable lose its dialog and fall back to the off switch (a1.46).
final class OfflineSetupRequestLedger {
  const OfflineSetupRequestLedger();

  bool pullMayDropRequest({
    required bool running,
    required bool tookRequest,
    required bool announced,
    required int seenRequestId,
    required int currentRequestId,
  }) {
    if (running) return false;
    if (tookRequest) return !announced;
    return seenRequestId == currentRequestId;
  }
}
