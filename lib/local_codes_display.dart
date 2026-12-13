import 'session_contract.dart';

/// A fresh result from the mounted native workspace, never from a session
/// transport. The host rechecks its display fence whenever a result is used.
typedef LocalCodesDisplay = Future<LocalDisplayResult?> Function(String owner);
typedef LocalDisplayResult = ({
  List<ReceivedCode> codes,
  // ID and digit count for request routing only. Not permission to display
  // or copy anything, even when the local code period is changing.
  Map<String, int> routing,
  bool Function() current,
});
