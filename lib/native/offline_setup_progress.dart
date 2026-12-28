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

  /// The set is being pulled (one request carries all of it).
  downloading,

  /// The pulled set is being published to custody in one atomic save.
  saving,

  /// Setup finished. The switch shows On from the server's own answer.
  on,

  /// Setup stopped with a reason worth showing.
  failed,

  /// The user stopped it. Nothing partial was published.
  cancelled,
}

typedef OfflineSetupState = ({
  OfflineSetupPhase phase,
  int? codes,
  String? message,
});

const OfflineSetupState offlineSetupIdle = (
  phase: OfflineSetupPhase.idle,
  codes: null,
  message: null,
);

/// One setup's progress. The native controller owns it; every surface reads it
/// through [offlineSetup], and only Cancel stops the work behind it.
class OfflineSetupProgressSource extends ChangeNotifier {
  OfflineSetupState _state = offlineSetupIdle;
  bool _cancelRequested = false;

  OfflineSetupState get state => _state;

  /// True once the user pressed Cancel. The run checks it between its own
  /// steps, so nothing partial is ever published.
  bool get cancelRequested => _cancelRequested;

  bool get running => switch (_state.phase) {
    OfflineSetupPhase.verifying ||
    OfflineSetupPhase.listing ||
    OfflineSetupPhase.downloading ||
    OfflineSetupPhase.saving => true,
    _ => false,
  };

  void _set(OfflineSetupState next) {
    if (next == _state) return;
    _state = next;
    notifyListeners();
  }

  void begin() {
    _cancelRequested = false;
    _set((phase: OfflineSetupPhase.verifying, codes: null, message: null));
  }

  void listing(int codes) => _set((
    phase: OfflineSetupPhase.listing,
    codes: codes,
    message: null,
  ));

  void downloading(int codes) => _set((
    phase: OfflineSetupPhase.downloading,
    codes: codes,
    message: null,
  ));

  void saving(int codes) =>
      _set((phase: OfflineSetupPhase.saving, codes: codes, message: null));

  void finish() =>
      _set((phase: OfflineSetupPhase.on, codes: _state.codes, message: null));

  void fail(String message) => _set((
    phase: OfflineSetupPhase.failed,
    codes: _state.codes,
    message: message,
  ));

  void cancel() {
    _cancelRequested = true;
    _set((
      phase: OfflineSetupPhase.cancelled,
      codes: _state.codes,
      message: null,
    ));
  }

  void reset() {
    _cancelRequested = false;
    _set(offlineSetupIdle);
  }
}

/// The controller's source. Overridden where the source is owned; reading it
/// without an override is a wiring mistake, not an empty setup.
final offlineSetupSource = Provider<OfflineSetupProgressSource>(
  (ref) => throw StateError('Missing offline setup source'),
);

final offlineSetup =
    NotifierProvider<OfflineSetupProgress, OfflineSetupState>(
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
