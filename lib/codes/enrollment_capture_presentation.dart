import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../qr_camera.dart';

typedef EnrollmentCaptureView = ({
  bool manual,
  bool showKey,
  bool keyValid,
  bool noCamera,
  QrCameraProblem? problem,
  String notice,
  bool noticeIsProgress,
});

final enrollmentCapturePresentation =
    NotifierProvider<EnrollmentCapturePresentation, EnrollmentCaptureView>(
      EnrollmentCapturePresentation.new,
    );

/// One panel's capture presentation, without storing camera frames, QR bodies
/// or the raw setup key.
final class EnrollmentCapturePresentation
    extends Notifier<EnrollmentCaptureView> {
  @override
  EnrollmentCaptureView build() => _empty();

  EnrollmentCaptureView _empty({bool manual = false, bool noCamera = false}) =>
      (
        manual: manual,
        showKey: false,
        keyValid: false,
        noCamera: noCamera,
        problem: null,
        notice: '',
        noticeIsProgress: false,
      );

  void reset() => state = _empty();

  void toggleMode() => state = _empty(manual: !state.manual);

  void keyValidity(bool valid) => _update(keyValid: valid);

  void toggleKeyVisibility() => _update(showKey: !state.showKey);

  void cameraProblem(QrCameraProblem problem) {
    if (problem == QrCameraProblem.unavailable) {
      state = _empty(manual: true, noCamera: true);
    } else {
      _update(problem: problem);
    }
  }

  void notice(String value, {bool progress = false}) =>
      _update(notice: value, progress: progress);

  void clearProgress(String expected) {
    if (state.noticeIsProgress && state.notice == expected) notice('');
  }

  void _update({
    bool? showKey,
    bool? keyValid,
    QrCameraProblem? problem,
    String? notice,
    bool? progress,
  }) => state = (
    manual: state.manual,
    showKey: showKey ?? state.showKey,
    keyValid: keyValid ?? state.keyValid,
    noCamera: state.noCamera,
    problem: problem ?? state.problem,
    notice: notice ?? state.notice,
    noticeIsProgress: progress ?? state.noticeIsProgress,
  );
}
