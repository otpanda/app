import 'package:flutter_riverpod/flutter_riverpod.dart';

/// One dialog's display snapshot. The read store still owns validity and the
/// clipboard path checks it again at the moment of use.
final class GeneratedDialogView {
  final String? code;
  final int seconds;
  final String error;

  const GeneratedDialogView({this.code, this.seconds = 0, this.error = ''});

  @override
  String toString() => 'GeneratedDialogView(redacted)';

  @override
  bool operator ==(Object other) =>
      other is GeneratedDialogView &&
      code == other.code &&
      seconds == other.seconds &&
      error == other.error;

  @override
  int get hashCode => Object.hash(code, seconds, error);
}

final generatedDialogPresentation =
    NotifierProvider<GeneratedDialogPresentation, GeneratedDialogView>(
      GeneratedDialogPresentation.new,
    );

final class GeneratedDialogPresentation extends Notifier<GeneratedDialogView> {
  @override
  GeneratedDialogView build() => const GeneratedDialogView();

  void show({String? code, int seconds = 0, String error = ''}) =>
      state = GeneratedDialogView(code: code, seconds: seconds, error: error);
}
