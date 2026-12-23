import 'package:flutter_riverpod/flutter_riverpod.dart';

typedef PhoneRequesterView = ({
  String status,
  String? failureCode,
  bool busy,
  Object? qrFrame,
});

final phoneRequesterPresentation =
    NotifierProvider<PhoneRequesterPresentation, PhoneRequesterView>(
      PhoneRequesterPresentation.new,
    );

/// A mounted requester view. The displayed QR payload stays with the command
/// adapter; this marker only announces that there is a fresh frame to show.
final class PhoneRequesterPresentation extends Notifier<PhoneRequesterView> {
  @override
  PhoneRequesterView build() =>
      (status: 'starting', failureCode: null, busy: false, qrFrame: null);

  bool start({required bool preparing}) {
    if (state.busy) return false;
    state = preparing
        ? (status: 'starting', failureCode: null, busy: true, qrFrame: null)
        : (
            status: state.status,
            failureCode: state.failureCode,
            busy: true,
            qrFrame: state.qrFrame,
          );
    return true;
  }

  void finish() => state = (
    status: state.status,
    failureCode: state.failureCode,
    busy: false,
    qrFrame: state.qrFrame,
  );

  void show(String status, {String? failureCode, bool newQr = false}) =>
      state = (
        status: status,
        failureCode: failureCode ?? state.failureCode,
        busy: state.busy,
        qrFrame: newQr ? Object() : state.qrFrame,
      );
}
