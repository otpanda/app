import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'sharing_contract.dart';

enum SharingAcceptPhase { ready, accepting, accepted, failed }

typedef SharingAcceptView = ({
  SharingAcceptPhase phase,
  InviteAccepted? grant,
  String error,
  bool unconfirmed,
});

final sharingAcceptPresentation =
    NotifierProvider<SharingAcceptPresentation, SharingAcceptView>(
      SharingAcceptPresentation.new,
    );

/// One invite sheet's visible result. The invite token and its consumption are
/// owned by the host, never the provider.
final class SharingAcceptPresentation extends Notifier<SharingAcceptView> {
  @override
  SharingAcceptView build() => (
    phase: SharingAcceptPhase.ready,
    grant: null,
    error: '',
    unconfirmed: false,
  );

  bool begin({required bool oneUse}) {
    if (state.phase == SharingAcceptPhase.accepting ||
        state.phase == SharingAcceptPhase.accepted ||
        (oneUse && state.phase == SharingAcceptPhase.failed)) {
      return false;
    }
    state = (
      phase: SharingAcceptPhase.accepting,
      grant: null,
      error: '',
      unconfirmed: false,
    );
    return true;
  }

  void accept(InviteAccepted grant) => state = (
    phase: SharingAcceptPhase.accepted,
    grant: grant,
    error: '',
    unconfirmed: false,
  );
  void fail(String error, {bool unconfirmed = false}) => state = (
    phase: SharingAcceptPhase.failed,
    grant: null,
    error: error,
    unconfirmed: unconfirmed,
  );
}
