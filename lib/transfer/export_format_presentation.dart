import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../otp_notice.dart';
import 'export_plan.dart';

typedef ExportNotice = ({String text, OtpNoticeSeverity severity});
typedef ExportQrControls = ({
  Object token,
  int index,
  int count,
  int unavailable,
  bool displayNameNote,
  List<GoogleExportNote> notes,
});
typedef ExportFormatView = ({
  String? pendingFormat,
  ExportQrControls? qr,
  ExportNotice? notice,
});

final exportFormatPresentation =
    NotifierProvider<ExportFormatPresentation, ExportFormatView>(
      ExportFormatPresentation.new,
    );

/// Only status and navigation metadata. The QR payload and opened entries stay
/// in the foreground-gated export workflow, not this provider.
final class ExportFormatPresentation extends Notifier<ExportFormatView> {
  @override
  ExportFormatView build() => (pendingFormat: null, qr: null, notice: null);

  bool begin(String format) {
    if (state.pendingFormat != null || state.qr != null) return false;
    state = (pendingFormat: format, qr: null, notice: null);
    return true;
  }

  void finish() =>
      state = (pendingFormat: null, qr: state.qr, notice: state.notice);

  void notice(ExportNotice notice) => state = (
    pendingFormat: state.pendingFormat,
    qr: state.qr,
    notice: notice,
  );

  void drop(ExportNotice? notice) =>
      state = (pendingFormat: state.pendingFormat, qr: null, notice: notice);

  void showQr({
    required Object token,
    required int count,
    required int unavailable,
    required bool displayNameNote,
    required List<GoogleExportNote> notes,
  }) {
    if (count <= 0) return;
    state = (
      pendingFormat: state.pendingFormat,
      qr: (
        token: token,
        index: 0,
        count: count,
        unavailable: unavailable,
        displayNameNote: displayNameNote,
        notes: List.unmodifiable(notes),
      ),
      notice: null,
    );
  }

  void move(Object token, int delta) {
    final qr = state.qr;
    if (qr == null || !identical(qr.token, token)) return;
    final index = qr.index + delta;
    if (index < 0 || index >= qr.count) return;
    state = (
      pendingFormat: state.pendingFormat,
      notice: state.notice,
      qr: (
        token: qr.token,
        index: index,
        count: qr.count,
        unavailable: qr.unavailable,
        displayNameNote: qr.displayNameNote,
        notes: qr.notes,
      ),
    );
  }
}
