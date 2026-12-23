import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Display-only fields from the typed status response. Mailbox addresses,
/// credential state, session authority and raw replies never enter this view.
typedef GmailStatusView = ({
  bool ready,
  bool passkey,
  bool delayed,
  bool blocked,
  int pending,
  int skipped,
  int leftoverLabels,
  int leftoverFilters,
});

typedef GmailConnectView = ({
  GmailStatusView status,
  bool checking,
  bool claim,
  bool busy,
  String error,
});

final gmailConnectPresentation =
    NotifierProvider<GmailConnectPresentation, GmailConnectView>(
      GmailConnectPresentation.new,
    );

final class GmailConnectPresentation extends Notifier<GmailConnectView> {
  int _unproven = 0;
  bool _returnClaim = false;

  @override
  GmailConnectView build() => (
    status: (
      ready: false,
      passkey: false,
      delayed: false,
      blocked: false,
      pending: 0,
      skipped: 0,
      leftoverLabels: 0,
      leftoverFilters: 0,
    ),
    checking: true,
    claim: false,
    busy: false,
    error: '',
  );

  void markClaim(bool value) {
    _returnClaim = value;
    if (!value) _update(claim: false);
  }

  void say(String error) => _update(error: error);

  void checked({
    GmailStatusView? status,
    required bool hasGmailSource,
    required bool failed,
  }) {
    _returnClaim = _returnClaim && (status?.ready ?? true);
    if (_returnClaim && !hasGmailSource && ++_unproven >= 2) {
      _returnClaim = false;
    }
    _update(
      status: status,
      claim: _returnClaim,
      checking: false,
      error: failed ? '' : null,
    );
  }

  bool begin() {
    if (state.busy) return false;
    _returnClaim = false;
    _update(busy: true, error: '', claim: false);
    return true;
  }

  void finish() => _update(busy: false);

  void _update({
    GmailStatusView? status,
    bool? checking,
    bool? claim,
    bool? busy,
    String? error,
  }) => state = (
    status: status ?? state.status,
    checking: checking ?? state.checking,
    claim: claim ?? state.claim,
    busy: busy ?? state.busy,
    error: error ?? state.error,
  );
}

typedef GmailDisconnectView = ({bool busy, String error});

final gmailDisconnectPresentation =
    NotifierProvider<GmailDisconnectPresentation, GmailDisconnectView>(
      GmailDisconnectPresentation.new,
    );

final class GmailDisconnectPresentation extends Notifier<GmailDisconnectView> {
  @override
  GmailDisconnectView build() => (busy: false, error: '');

  bool begin() {
    if (state.busy) return false;
    state = (busy: true, error: '');
    return true;
  }

  void finish() => state = (busy: false, error: state.error);
  void say(String error) => state = (busy: state.busy, error: error);
}
