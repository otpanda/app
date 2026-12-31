import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Where an offline setup is. One value for the settings row, the setup dialog
/// and the Codes page card, so the three surfaces cannot disagree (app#669).
enum OfflineSetupPhase {
  /// Nothing running and nothing to say.
  idle,

  /// This device is being verified and the offline key enrolled.
  verifying,

  /// The server listed the set; [OfflineSetupState.codes] is how many.
  listing,

  /// The set is being pulled, in as many batches as the vault needs.
  downloading,

  /// The pulled set is being published to custody in one atomic save.
  saving,

  /// The server asked us to slow down. The run is waiting and will resend; the
  /// counts stay where they are, so the dialog does not look like a hang.
  waiting,

  /// Setup finished. The switch shows On from the server's own answer.
  on,

  /// Setup stopped with a reason worth showing.
  failed,

  /// The user stopped it. Nothing partial was published.
  cancelled,
}

typedef OfflineSetupState = ({
  OfflineSetupPhase phase,

  /// How many codes this phase has reached: listed, downloaded so far, saved.
  int? codes,

  /// How many codes the server listed, once it has said. With [codes] this is
  /// the "x of y" the setup dialog shows while a large vault is pulled in batches.
  int? total,
  String? message,
});

const OfflineSetupState offlineSetupIdle = (
  phase: OfflineSetupPhase.idle,
  codes: null,
  total: null,
  message: null,
);

/// One setup's progress. The native controller owns it; every surface reads it
/// through [offlineSetup], and only Cancel stops the work behind it.
class OfflineSetupProgressSource extends ChangeNotifier {
  OfflineSetupState _state = offlineSetupIdle;
  bool _cancelRequested = false;
  bool _expected = false;
  bool _pending = false;
  bool _expectedByUser = false;

  OfflineSetupState get state => _state;

  /// True once the user pressed Cancel. The run checks it between its own
  /// steps, so nothing partial is ever published.
  bool get cancelRequested => _cancelRequested;

  bool get running => switch (_state.phase) {
    OfflineSetupPhase.verifying ||
    OfflineSetupPhase.listing ||
    OfflineSetupPhase.downloading ||
    OfflineSetupPhase.saving ||
    OfflineSetupPhase.waiting => true,
    _ => false,
  };

  void _set(OfflineSetupState next) {
    if (next == _state) return;
    _state = next;
    notifyListeners();
  }

  /// The user asked for this device to be set up. The next setup that starts
  /// consumes it, so only a setup they asked for opens the dialog.
  void expectSetup() {
    _expected = true;
    _pending = true;
    _requestId++;
    notifyListeners();
  }

  /// True from the moment the user asks for a setup until that setup settles or
  /// is declined. The row keeps its loading state across the whole of it: the
  /// gap between the tap and the first stage has neither an enrollment nor a
  /// progress to read, and showing the off switch there is the flicker.
  bool get pending => _pending;

  /// Bumped every time the user asks for a setup. A pull records the id it ran
  /// under, so it can tell whether it is the pull that followed that request.
  int get requestId => _requestId;
  int _requestId = 0;

  /// Hands the request to the run that is about to start. The pull takes it
  /// BEFORE it resets the source, otherwise the reset would swallow it and the
  /// dialog the user asked for would never open.
  bool takeExpectation() {
    final expected = _expected;
    _expected = false;
    return expected;
  }

  /// Drops a request that will never become a setup (the enrollment failed).
  void clearExpectation() {
    _expected = false;
    if (!_pending) return;
    _pending = false;
    notifyListeners();
  }

  /// True while the running setup is one the user asked for.
  bool get expectedByUser => _expectedByUser;

  void begin({bool expectedByUser = false}) {
    _cancelRequested = false;
    _expectedByUser = expectedByUser;
    _expected = false;
    _set((
      phase: OfflineSetupPhase.verifying,
      codes: null,
      total: null,
      message: null,
    ));
  }

  void listing(int codes) => _set((
    phase: OfflineSetupPhase.listing,
    codes: codes,
    total: codes,
    message: null,
  ));

  void downloading(int codes) => _set((
    phase: OfflineSetupPhase.downloading,
    codes: codes,
    total: _state.total,
    message: null,
  ));

  void saving(int codes) => _set((
    phase: OfflineSetupPhase.saving,
    codes: codes,
    total: _state.total,
    message: null,
  ));

  void waiting() => _set((
    phase: OfflineSetupPhase.waiting,
    codes: _state.codes,
    total: _state.total,
    message: null,
  ));

  void _settle() => _expectedByUser = false;

  void finish() {
    _pending = false;
    _settle();
    _set((
      phase: OfflineSetupPhase.on,
      codes: _state.codes,
      total: _state.total,
      message: null,
    ));
  }

  void fail(String message) {
    _pending = false;
    _settle();
    _set((
      phase: OfflineSetupPhase.failed,
      codes: _state.codes,
      total: _state.total,
      message: message,
    ));
  }

  void cancel() {
    _cancelRequested = true;
    _pending = false;
    _settle();
    _set((
      phase: OfflineSetupPhase.cancelled,
      codes: _state.codes,
      total: _state.total,
      message: null,
    ));
  }

  void reset() {
    _cancelRequested = false;
    _expected = false;
    _settle();
    _set(offlineSetupIdle);
  }
}

/// The controller's source. Overridden where the source is owned; reading it
/// without an override is a wiring mistake, not an empty setup.
final offlineSetupSource = Provider<OfflineSetupProgressSource>(
  (ref) => throw StateError('Missing offline setup source'),
);

final offlineSetup = NotifierProvider<OfflineSetupProgress, OfflineSetupState>(
  OfflineSetupProgress.new,
);

final class OfflineSetupProgress extends Notifier<OfflineSetupState> {
  @override
  OfflineSetupState build() {
    final source = ref.watch(offlineSetupSource);
    void publish() {
      if (ref.mounted) state = source.state;
    }

    source.addListener(publish);
    ref.onDispose(() => source.removeListener(publish));
    return source.state;
  }
}
