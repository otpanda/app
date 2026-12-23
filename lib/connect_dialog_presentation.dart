import 'package:flutter_riverpod/flutter_riverpod.dart';

typedef ConnectDialogView = ({bool busy, String message});

/// Each mounted consent dialog supplies its own container. Host bridges own
/// the pending intent, consent action and navigation out of the browser.
final connectDialogPresentation =
    NotifierProvider<ConnectDialogPresentation, ConnectDialogView>(
      ConnectDialogPresentation.new,
    );

final class ConnectDialogPresentation extends Notifier<ConnectDialogView> {
  @override
  ConnectDialogView build() => (busy: false, message: '');

  bool begin() {
    if (state.busy) return false;
    state = (busy: true, message: '');
    return true;
  }

  void fail(String message) => state = (busy: false, message: message);
}
