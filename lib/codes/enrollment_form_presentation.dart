import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../public_service_catalog.dart';

typedef EnrollmentFormView = ({
  bool ready,
  String? issuer,
  bool busy,
  String error,
  PublicService? chosen,
  List<PublicService> suggestions,
});

final enrollmentFormPresentation =
    NotifierProvider<EnrollmentFormPresentation, EnrollmentFormView>(
      EnrollmentFormPresentation.new,
    );

/// One enrollment form's review and save presentation. Raw setup key input and
/// the parsed credential never enter this provider.
final class EnrollmentFormPresentation extends Notifier<EnrollmentFormView> {
  static const EnrollmentFormView _initial = (
    ready: false,
    issuer: null,
    busy: false,
    error: '',
    chosen: null,
    suggestions: <PublicService>[],
  );

  @override
  EnrollmentFormView build() => _initial;

  void review(String? issuer) => state = (
    ready: true,
    issuer: issuer,
    busy: false,
    error: '',
    chosen: state.chosen,
    suggestions: state.suggestions,
  );

  void reset() => state = _initial;

  void suggest(Iterable<PublicService> services) =>
      _catalogue(state.chosen, List.unmodifiable(services));

  void choose(PublicService? value) => _catalogue(value, const []);

  void _catalogue(PublicService? chosen, List<PublicService> suggestions) =>
      state = (
        ready: state.ready,
        issuer: state.issuer,
        busy: state.busy,
        error: state.error,
        chosen: chosen,
        suggestions: suggestions,
      );

  bool beginSave() {
    if (!state.ready || state.busy) return false;
    _saveState(true, '');
    return true;
  }

  void nameRequired() => _saveState(false, 'Enter a name.');

  void saveFailed() => _saveState(
    false,
    'Could not add authenticator. Check the key and try again.',
  );

  void _saveState(bool busy, String error) => state = (
    ready: state.ready,
    issuer: state.issuer,
    busy: busy,
    error: error,
    chosen: state.chosen,
    suggestions: state.suggestions,
  );
}
