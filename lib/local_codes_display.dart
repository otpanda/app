import 'session_contract.dart';

const localPrecomputeLeadMs = 1750;

/// A fresh result from the mounted native workspace, never from a session
/// transport. The host rechecks its display fence whenever a result is used.
typedef LocalCodesDisplay = Future<LocalDisplayResult?> Function(
  String owner, {
  Map<String, int>? periodStarts,
});
typedef LocalDisplayResult = ({
  List<ReceivedCode> codes,
  Set<String> invalidated,
  // Current authorizes foreground use only. Presentation may retain a period
  // already checked, but can never authorize a new read or a clipboard write.
  bool Function() current,
  bool Function() present,
});

/// One shot, verified fresh at a cold native renewal. Not a reusable read.
typedef TakeColdRenewalDisplay = LocalDisplayResult? Function(String owner);
