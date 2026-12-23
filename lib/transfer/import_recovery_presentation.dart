import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../otp_notice.dart';

typedef RecoveryNotice = ({String text, OtpNoticeSeverity severity});
typedef ImportRecoveryView = ({
  bool checking,
  bool ready,
  RecoveryNotice? status,
  RecoveryNotice? notice,
});

final importRecoveryPresentation =
    NotifierProvider<ImportRecoveryPresentation, ImportRecoveryView>(
      ImportRecoveryPresentation.new,
    );

/// A rendered snapshot only. Journal records, recovery decisions and the
/// verified saver are deliberately kept out of presentation state.
final class ImportRecoveryPresentation extends Notifier<ImportRecoveryView> {
  @override
  ImportRecoveryView build() =>
      (checking: false, ready: false, status: null, notice: null);

  bool begin() {
    if (state.checking) return false;
    state = (
      checking: true,
      ready: state.ready,
      status: state.status,
      notice: state.notice,
    );
    return true;
  }

  void finish() => state = (
    checking: false,
    ready: state.ready,
    status: state.status,
    notice: state.notice,
  );

  void ready() => state = (
    checking: state.checking,
    ready: true,
    status: null,
    notice: state.notice,
  );

  void wait({RecoveryNotice? status}) => state = (
    checking: state.checking,
    ready: false,
    status: status ?? state.status,
    notice: state.notice,
  );

  void notice(RecoveryNotice? notice) => state = (
    checking: state.checking,
    ready: state.ready,
    status: state.status,
    notice: notice,
  );
}
