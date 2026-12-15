import 'session_contract.dart';

/// One active Codes widget lifetime. Closing synchronously fences pending
/// reads and drops reuse state without changing native workspace admission.
final class LocalCodesDisplayScope {
  bool _active = true;
  bool get active => _active;
  final _closeListeners = <void Function()>{};

  void Function() onClose(void Function() listener) {
    if (!_active) {
      listener();
      return () {};
    }
    _closeListeners.add(listener);
    return () => _closeListeners.remove(listener);
  }

  void close() {
    if (!_active) return;
    _active = false;
    final listeners = _closeListeners.toList();
    _closeListeners.clear();
    for (final listener in listeners) {
      listener();
    }
  }
}

/// A fresh result from the mounted native workspace, never from a session
/// transport. The host rechecks its display fence whenever a result is used.
typedef LocalCodesDisplay = Future<LocalDisplayResult?> Function(
  String owner,
  LocalCodesDisplayScope mount,
);
typedef LocalDisplayResult = ({
  List<ReceivedCode> codes,
  // ID and digit count for request routing only. Not permission to display
  // or copy anything, even when the local code period is changing.
  Map<String, int> routing,
  bool Function() current,
});
