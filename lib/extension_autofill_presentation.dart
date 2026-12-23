import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'extension_autofill_feedback.dart';

typedef ExtensionAutofillStatus = ({
  int total,
  int granted,
  AutofillFeedback? feedback,
});
typedef ExtensionAutofillView = ({
  bool busy,
  int total,
  int granted,
  AutofillFeedback? feedback,
});

final extensionAutofillPresentation =
    NotifierProvider<ExtensionAutofillPresentation, ExtensionAutofillView>(
      ExtensionAutofillPresentation.new,
    );

/// Permission counts and feedback only; the actual browser action, candidate
/// origins and permission grants never enter this presentation scope.
final class ExtensionAutofillPresentation
    extends Notifier<ExtensionAutofillView> {
  @override
  ExtensionAutofillView build() =>
      (busy: true, total: 0, granted: 0, feedback: null);

  void working(bool busy) => state = (
    busy: busy,
    total: state.total,
    granted: state.granted,
    feedback: state.feedback,
  );
  void counted(ExtensionAutofillStatus status) => state = (
    busy: state.busy,
    total: status.total,
    granted: status.granted,
    feedback: state.feedback,
  );
  void say(AutofillFeedback? feedback) => state = (
    busy: state.busy,
    total: state.total,
    granted: state.granted,
    feedback: feedback,
  );
}
