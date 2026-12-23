import 'package:flutter_riverpod/flutter_riverpod.dart';

typedef ReviewDialogView = ({
  String phase,
  Map<String, dynamic>? summary,
  bool proof,
  bool busy,
});

bool reviewOutcomeUnconfirmed(String phase) =>
    phase == 'unknown' || phase == 'pending' || phase == 'submitting';

bool canConfirmReview(ReviewDialogView view) =>
    view.phase == 'confirm' && !view.busy && view.summary != null;

final reviewDialogState =
    NotifierProvider<ReviewDialogPresentation, ReviewDialogView>(
      ReviewDialogPresentation.new,
    );

/// Dialog-scoped presentation only. The bridge owns preparation, deliberate
/// confirmation, status reads and their access checks.
final class ReviewDialogPresentation extends Notifier<ReviewDialogView> {
  @override
  ReviewDialogView build() =>
      (phase: 'loading', summary: null, proof: true, busy: true);

  void resume(String phase) => _update(phase: phase, busy: false);

  void prepared(Map<String, dynamic> summary) => state = (
    phase: 'confirm',
    summary: Map.unmodifiable(summary),
    proof: summary['proofRequired'] != false,
    busy: false,
  );

  bool beginConfirmation({
    bool Function(ReviewDialogView) accepts = canConfirmReview,
  }) {
    if (!canConfirmReview(state) || !accepts(state)) return false;
    _update(phase: 'authenticating', busy: true);
    return true;
  }

  bool beginStatusCheck() {
    if (state.busy || !reviewOutcomeUnconfirmed(state.phase)) return false;
    _update(busy: true);
    return true;
  }

  void retire() =>
      state = (phase: 'idle', summary: null, proof: true, busy: false);

  void _update({String? phase, required bool busy}) => state = (
    phase: phase ?? state.phase,
    summary: state.summary,
    proof: state.proof,
    busy: busy,
  );
}
