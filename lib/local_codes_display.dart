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
  bool Function() current,
});
