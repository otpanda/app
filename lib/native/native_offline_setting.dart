import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../account_security/scoped_read.dart';
import '../otp_notice.dart';
import 'native_offline_enrollment.dart';
import 'offline_setup_progress.dart';

typedef NativeOfflineSettingAffordances = ({bool canSetUp, bool canDisable});
typedef NativeOfflineSettingAffordanceSource = ({
  Listenable changes,
  NativeOfflineSettingAffordances Function() read,
});

/// One yes/no answer to "can this device genuinely generate codes offline?",
/// and the control for it. On means the catalog check the Codes notice uses
/// says every managed entry has a usable key on this device. Turning it on
/// runs the existing verified setup and only shows On once codes are usable.
/// Turning it off deletes this device's offline copies locally, without
/// waiting for the server; cloud originals and other devices are untouched.
class NativeOfflineSetting extends StatelessWidget {
  const NativeOfflineSetting({
    super.key,
    required this.enrollment,
    this.readiness,
    this.readinessChanges,
    this.readinessIdentity,
    this.pendingOfflineWork,
    this.pendingOfflineKeys,
    this.discardPendingOfflineWork,
    this.captureDisable,
    this.canSetUp = true,
    this.canDisable = true,
    this.affordances,
    this.setupProgress,
  });
  final NativeOfflineEnrollment enrollment;

  /// Catalog readiness for the current owner, shared with the Codes notice.
  /// Only a checked value for the current workspace can make the switch On.
  /// The owner of this callback can retain a checked value across route visits.
  final Future<bool?> Function(String owner)? readiness;

  /// Notifies when the inputs to [readiness] may have changed.
  final Listenable? readinessChanges;

  /// A change withdraws the old proof, not the user-initiated spinner. The
  /// host keys this widget separately by the enclosing sign-in/unlock scope.
  final Object? readinessIdentity;

  /// Offline changes still waiting to reach the server (the whole queue).
  final int Function()? pendingOfflineWork;

  /// True when the queue holds authenticator keys added offline.
  final bool Function()? pendingOfflineKeys;

  /// The Discard choice: forgets the whole queue. True only when it ran.
  final Future<bool> Function()? discardPendingOfflineWork;

  /// Production requires a current, bound workspace before showing the OFF
  /// dialog. A supplied capture callback returning null is a refusal.
  final Future<LocalOfflineDisable?> Function()? captureDisable;
  final bool canSetUp, canDisable;

  // A presentation-only projection. Setup, capture and confirmation keep
  // their existing live owner, session, foreground and lock checks.
  final NativeOfflineSettingAffordanceSource? affordances;

  /// The controller's setup progress, so the row's spinner covers the whole
  /// setup - enrollment and the one-go download - not just the enrollment.
  final OfflineSetupProgressSource? setupProgress;

  @override
  Widget build(BuildContext context) {
    final progress = setupProgress;
    return ProviderScope(
      overrides: [
        if (progress != null) offlineSetupSource.overrideWithValue(progress),
      ],
      child: _NativeOfflineView(config: this),
    );
  }
}

class _NativeOfflineView extends ConsumerStatefulWidget {
  const _NativeOfflineView({required this.config});
  final NativeOfflineSetting config;

  @override
  ConsumerState<_NativeOfflineView> createState() =>
      _NativeOfflineSettingState();
}

// Sample only for this confirmation, after the existing workspace proof.
// The immutable result never changes what an already-open dialog asks to do.
final _offlineOffWarning = Provider.autoDispose
    .family<({int pending, bool retainsKeys}), (NativeOfflineSetting, Object)>((
      ref,
      request,
    ) {
      final config = request.$1;
      return (
        pending: config.pendingOfflineWork?.call() ?? 0,
        retainsKeys: config.pendingOfflineKeys?.call() ?? false,
      );
    });

final _offlineAffordances = NotifierProvider.autoDispose
    .family<
      _OfflineAffordances,
      NativeOfflineSettingAffordances,
      NativeOfflineSettingAffordanceSource
    >(_OfflineAffordances.new);

final class _OfflineAffordances
    extends Notifier<NativeOfflineSettingAffordances> {
  _OfflineAffordances(this.source);
  final NativeOfflineSettingAffordanceSource source;

  @override
  NativeOfflineSettingAffordances build() {
    var pending = false;
    var disposed = false;
    void changed() {
      if (pending) return;
      pending = true;
      // A workspace or enrollment notification can arrive during a sibling
      // build. Repaint afterward without changing the command fences.
      scheduleMicrotask(() {
        pending = false;
        if (!disposed && ref.mounted) state = source.read();
      });
    }

    source.changes.addListener(changed);
    ref.onDispose(() {
      disposed = true;
      source.changes.removeListener(changed);
    });
    return source.read();
  }
}

typedef _ReadinessProof = ({String owner, bool ready});

typedef _RowState = ({
  String? owner,
  bool busy,
  bool enabled,
  bool confirmed,
  bool eraseUnknown,
  String? message,
});

final class _OfflineRow extends Notifier<_RowState> {
  _OfflineRow(this.enrollment);
  final NativeOfflineEnrollment enrollment;
  int _toggle = 0;
  bool _refreshQueued = false;

  _RowState _snapshot() => (
    owner: enrollment.owner,
    busy: enrollment.busy || _toggle != 0,
    enabled: enrollment.enabled,
    confirmed: enrollment.confirmed,
    eraseUnknown: enrollment.eraseUnknown,
    message: enrollment.message,
  );

  @override
  _RowState build() {
    void publish() {
      if (_refreshQueued) return;
      _refreshQueued = true;
      scheduleMicrotask(() {
        _refreshQueued = false;
        if (ref.mounted) state = _snapshot();
      });
    }

    enrollment.addListener(publish);
    ref.onDispose(() => enrollment.removeListener(publish));
    return _snapshot();
  }

  Future<void> toggle(Future<void> Function() action) async {
    if (_toggle != 0 || enrollment.busy) return;
    _toggle++;
    state = _snapshot();
    try {
      await action();
    } finally {
      _toggle--;
      if (ref.mounted) state = _snapshot();
    }
  }
}

class _NativeOfflineSettingState extends ConsumerState<_NativeOfflineView> {
  NativeOfflineSetting get config => widget.config;
  late NotifierProvider<_OfflineRow, _RowState> _rowProvider;

  /// The dialog opens on the first real stage of a setup the user asked for,
  /// not on the tap: a setup with nothing to fetch never shows one, so it
  /// cannot sit on "Verifying" forever.
  bool _setupDialogOpen = false;
  late NotifierProvider<
    ScopedAccountRead<_ReadinessProof?>,
    ScopedReadState<_ReadinessProof?>
  >
  _readyProvider;
  bool _refreshQueued = false;

  /// True from the moment the user taps the switch until the toggle's own work
  /// returns. It covers the gap before the enrollment reports itself busy, so
  /// the switch never falls back to "off" between the tap and the setup.
  bool get _enabling => ref.read(offlineRowEnabling);
  void _setEnabling(bool value) =>
      ref.read(offlineRowEnabling.notifier).set(value);

  /// A request that nothing ever serves must not leave the row loading: if no
  /// setup is running five seconds after the tap, the row goes back to the
  /// truth. It re-arms while the tap's own work is still going, so a slow
  /// passkey check or enrollment never trips it.
  Timer? _pendingGuard;

  /// A readiness read that never returns must not spin forever: the row loads
  /// while the read is in flight and falls back to the switch once the wait is
  /// over, so a hung read ends as Off rather than as a permanent spinner.
  Timer? _readGuard;
  bool _readGuardExpired = false;

  @override
  void initState() {
    super.initState();
    config.readinessChanges?.addListener(_changed);
    config.enrollment.addListener(_changed);
    config.setupProgress?.addListener(_onSetupProgress);
    _bindRow();
    _bindReadiness();
  }

  void _bindRow() {
    final enrollment = config.enrollment;
    _rowProvider = NotifierProvider.autoDispose(() => _OfflineRow(enrollment));
  }

  void _bindReadiness() {
    final enrollment = config.enrollment;
    late final NotifierProvider<
      ScopedAccountRead<_ReadinessProof?>,
      ScopedReadState<_ReadinessProof?>
    >
    provider;
    provider = NotifierProvider.autoDispose(
      () => ScopedAccountRead(
        read: () async {
          final owner = enrollment.owner;
          final readiness = config.readiness;
          if (owner == null ||
              readiness == null ||
              !enrollment.confirmed ||
              !enrollment.enabled ||
              enrollment.eraseUnknown) {
            return null;
          }
          final ready = await readiness(owner);
          return enrollment.owner == owner && ready != null
              ? (owner: owner, ready: ready)
              : null;
        },
        current: () =>
            mounted &&
            identical(provider, _readyProvider) &&
            identical(config.enrollment, enrollment),
      ),
    );
    _readyProvider = provider;
    _changed();
  }

  @override
  void didUpdateWidget(_NativeOfflineView old) {
    super.didUpdateWidget(old);
    final prior = old.config;
    final newEnrollment = !identical(prior.enrollment, config.enrollment);
    final newSource = !identical(
      prior.readinessChanges,
      config.readinessChanges,
    );
    if (newEnrollment || newSource) {
      prior.readinessChanges?.removeListener(_changed);
      prior.enrollment.removeListener(_changed);
      config.readinessChanges?.addListener(_changed);
      config.enrollment.addListener(_changed);
    }
    if (!identical(prior.setupProgress, config.setupProgress)) {
      prior.setupProgress?.removeListener(_onSetupProgress);
      config.setupProgress?.addListener(_onSetupProgress);
    }
    if (newEnrollment) _bindRow();
    if (newEnrollment ||
        newSource ||
        prior.readinessIdentity != config.readinessIdentity) {
      _bindReadiness();
    }
  }

  @override
  void dispose() {
    _pendingGuard?.cancel();
    _readGuard?.cancel();
    config.readinessChanges?.removeListener(_changed);
    config.enrollment.removeListener(_changed);
    config.setupProgress?.removeListener(_onSetupProgress);
    super.dispose();
  }

  void _onSetupProgress() {
    final progress = config.setupProgress;
    if (progress == null || !mounted) return;
    if (!progress.running) {
      // A request that was declined never became a setup: close the dialog it
      // opened rather than leave it on a phase that will not move. A setup that
      // did run leaves its outcome (ready, failed, cancelled) on screen.
      final declined =
          _setupDialogOpen &&
          !progress.pending &&
          (progress.state.phase == OfflineSetupPhase.idle ||
              progress.state.phase == OfflineSetupPhase.verifying);
      _setupDialogOpen = false;
      if (declined) Navigator.of(context).maybePop();
      return;
    }
    if (!progress.expectedByUser || _setupDialogOpen) return;
    _setupDialogOpen = true;
    unawaited(_openSetupDialog());
  }

  void _changed() {
    _readGuardExpired = false;
    _readGuard?.cancel();
    _readGuard = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _readGuardExpired = true);
    });
    if (_refreshQueued) return;
    _refreshQueued = true;
    scheduleMicrotask(() {
      _refreshQueued = false;
      if (mounted) unawaited(ref.read(_readyProvider.notifier).refresh());
    });
  }

  void _armPendingGuard() {
    _pendingGuard?.cancel();
    _pendingGuard = Timer(const Duration(seconds: 5), () {
      if (!mounted) return;
      final progress = config.setupProgress;
      if (progress == null) return;
      if (progress.running) return;
      if (_enabling || config.enrollment.busy) {
        _armPendingGuard();
        return;
      }
      if (progress.pending) progress.clearExpectation();
    });
  }

  Future<void> _turnOn() async {
    final enrollment = config.enrollment;
    final owner = enrollment.owner;
    final row = _rowProvider;
    // Open the dialog on the request itself. Waiting for the pull to announce
    // its first stage left a tap with no dialog whenever the pull never ran:
    // a refusal that is silent from outside (an enrollment still settling) or a
    // pull that found its work already done. That is the "sometimes it doesn't
    // show" report. The dialog reads the shared progress, so it still says what
    // the setup is doing and settles on its outcome. Closing it leaves the
    // setup running; only Cancel stops it.
    config.setupProgress?.expectSetup();
    _armPendingGuard();
    final requested = config.setupProgress;
    if (requested != null && !_setupDialogOpen) {
      _setupDialogOpen = true;
      unawaited(_openSetupDialog());
    }
    _setEnabling(true);
    try {
      await ref.read(row.notifier).toggle(() async {
        await enrollment.setUp();
        if (!mounted ||
            !identical(row, _rowProvider) ||
            enrollment.owner != owner ||
            !enrollment.confirmed ||
            !enrollment.enabled ||
            enrollment.eraseUnknown) {
          // The setup never started, so a request that was never consumed must
          // not open a dialog later.
          config.setupProgress?.clearExpectation();
          return;
        }
        // Enrollment is not proof that saved codes are already readable. Keep
        // the user-initiated spinner through one scoped read, without waiting
        // indefinitely for native discovery. Later catalog events still read.
        await ref
            .read(_readyProvider.notifier)
            .refresh()
            .timeout(const Duration(seconds: 3), onTimeout: () {});
      });
    } finally {
      // The toggle's own work is over. From here the enrollment and the setup
      // progress report the row's state, so a setup that will not run stops
      // holding it loading instead of spinning forever.
      if (mounted) _setEnabling(false);
    }
  }

  Future<void> _turnOff() async {
    final capture = config.captureDisable;
    final enrollment = config.enrollment;
    final row = _rowProvider, identity = config.readinessIdentity;
    final owner = enrollment.owner;
    bool current() =>
        mounted &&
        identical(row, _rowProvider) &&
        config.readinessIdentity == identity &&
        enrollment.owner == owner;
    final proof = capture == null ? null : await capture();
    if (!mounted || !current() || (capture != null && proof == null)) return;
    final (:pending, retainsKeys: keys) = ref.read(
      _offlineOffWarning((config, Object())),
    );
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Turn off offline codes?'),
        content: Text(
          'This deletes every offline copy saved on this device. Codes in your account and offline copies on your other devices are not affected.'
          '${pending > 0 ? ' $pending ${pending == 1 ? 'change' : 'changes'} made on this device ${pending == 1 ? 'has' : 'have'} not reached the server yet.' : ''}'
          '${keys ? ' Syncing keeps them encrypted for upload only.' : ''}',
        ),
        actions: [
          TextButton(
            key: const Key('offline-off-cancel'),
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          if (pending > 0)
            TextButton(
              key: const Key('offline-off-sync'),
              onPressed: () => Navigator.of(context).pop('sync'),
              child: const Text('Sync when online'),
            ),
          TextButton(
            key: const Key('offline-off-confirm'),
            onPressed: () =>
                Navigator.of(context).pop(pending > 0 ? 'discard' : 'off'),
            child: Text(pending > 0 ? 'Discard' : 'Delete and turn off'),
          ),
        ],
      ),
    );
    if (choice == null || !current()) return;
    if (proof != null && !proof.current()) return;
    await ref
        .read(row.notifier)
        .toggle(
          () => enrollment.disable(
            proof: proof,
            discard: choice == 'discard'
                ? (config.discardPendingOfflineWork ?? () async => false)
                : null,
          ),
        );
  }

  Future<void> _openSetupDialog() async {
    if (!mounted) return;
    final progress = config.setupProgress;
    if (progress == null) {
      _setupDialogOpen = false;
      return;
    }
    await showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (context) => ProviderScope(
        overrides: [offlineSetupSource.overrideWithValue(progress)],
        child: const _OfflineSetupDialog(),
      ),
    );
    _setupDialogOpen = false;
  }

  @override
  Widget build(BuildContext context) {
    final enrollment = ref.watch(_rowProvider);
    final checked = ref.watch(_readyProvider);
    // A setup that is running shows the spinner, whether the work is the
    // enrollment or the download that follows it.
    final setupPhase = config.setupProgress == null
        ? OfflineSetupPhase.idle
        : ref.watch(offlineSetup).phase;
    final setupRunning = switch (setupPhase) {
      OfflineSetupPhase.verifying ||
      OfflineSetupPhase.listing ||
      OfflineSetupPhase.downloading ||
      OfflineSetupPhase.saving ||
      OfflineSetupPhase.waiting => true,
      _ => false,
    };
    // The row shows the truth once it has it. Before the first readiness read
    // returns there is no truth yet, so it loads rather than claiming Off and
    // flipping to On a moment later. A read after a setup or an enrollment is
    // the same wait: the setup has finished but the codes are not readable yet,
    // so showing Off there is the flicker he reported.
    final readPending = checked.loading && !_readGuardExpired;
    // A setup the user asked for keeps the row loading from the tap until it
    // settles, including the gap after the toggle's work returns and before the
    // pull announces its first stage.
    final setupPending = config.setupProgress?.pending ?? false;
    // A setup that has finished has saved the codes, but the row cannot claim
    // On until this device has read them back. Showing Off in that gap is the
    // flicker he reported after a manual enable, so hold the loading state for
    // that read, bounded by the same guard as any other read.
    final settling =
        config.readiness != null &&
        setupPhase == OfflineSetupPhase.on &&
        checked.value?.ready != true &&
        !_readGuardExpired;
    // Watched, not read: the row must rebuild when the toggle starts and ends.
    final enabling = ref.watch(offlineRowEnabling);
    final busy =
        enrollment.busy ||
        setupRunning ||
        readPending ||
        enabling ||
        setupPending ||
        settling;
    final on =
        enrollment.confirmed &&
        enrollment.enabled &&
        !enrollment.eraseUnknown &&
        checked.value?.owner == enrollment.owner &&
        checked.value?.ready == true;
    const title = Text('Offline authenticator codes');
    const subtitle = Text(
      'Use your own authenticator codes offline. Shared codes still expire. '
      'Your operating system protects the encrypted copy on this device.',
    );
    const controlWidth = 60.0;
    const toggleKey = Key('offline-setting-toggle');
    const spinner = SizedBox(
      width: controlWidth,
      child: Center(
        heightFactor: 1,
        child: SizedBox.square(
          dimension: 24,
          child: CircularProgressIndicator(
            key: Key('offline-setting-progress'),
            strokeWidth: 3,
            semanticsLabel: 'Updating offline authenticator codes',
          ),
        ),
      ),
    );
    final source = config.affordances;
    final affordances = source == null
        ? (canSetUp: config.canSetUp, canDisable: config.canDisable)
        : ref.watch(_offlineAffordances(source));
    final ValueChanged<bool>? onChanged =
        busy ||
            enrollment.owner == null ||
            enrollment.eraseUnknown ||
            (on ? !affordances.canDisable : !affordances.canSetUp)
        ? null
        : (enable) => enable ? _turnOn() : _turnOff();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final tile = ListTileTheme.of(context);
            final theme = Theme.of(context);
            final gap =
                (tile.horizontalTitleGap ?? 16) +
                2 * theme.visualDensity.horizontal;
            final longestWord = TextPainter(
              text: TextSpan(
                text: 'authenticator',
                style:
                    tile.titleTextStyle ??
                    (theme.useMaterial3
                        ? theme.textTheme.bodyLarge
                        : theme.textTheme.titleMedium),
              ),
              textDirection: Directionality.of(context),
              textScaler: MediaQuery.textScalerOf(context),
            )..layout();
            final needsFullTitle =
                longestWord.width > constraints.maxWidth - controlWidth - gap;
            longestWord.dispose();
            if (needsFullTitle) {
              // Give the title the full row. Keep one control slot beside
              // the subtitle so its center does not move during progress.
              return MergeSemantics(
                child: ListTile(
                  key: busy ? null : toggleKey,
                  contentPadding: EdgeInsets.zero,
                  enabled: busy || onChanged != null,
                  onTap: onChanged == null ? null : () => onChanged(!on),
                  title: title,
                  subtitle: Row(
                    children: [
                      const Expanded(child: subtitle),
                      SizedBox(width: gap.clamp(0.0, double.infinity)),
                      if (busy)
                        spinner
                      else
                        SizedBox(
                          width: controlWidth,
                          child: Center(
                            heightFactor: 1,
                            child: ExcludeFocus(
                              child: Switch(
                                value: on,
                                onChanged: onChanged,
                                materialTapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            }
            return busy
                ? const ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: title,
                    subtitle: subtitle,
                    trailing: spinner,
                  )
                : SwitchListTile(
                    key: toggleKey,
                    contentPadding: EdgeInsets.zero,
                    title: title,
                    subtitle: subtitle,
                    value: on,
                    onChanged: onChanged,
                  );
          },
        ),
        if (enrollment.message case final message?)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: OtpNotice(
              message: message,
              dismiss: OtpNoticeDismiss.persistent,
            ),
          ),
        if (enrollment.eraseUnknown && !busy)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              onPressed: config.enrollment.refresh,
              child: const Text('Check offline status'),
            ),
          ),
      ],
    );
  }
}

/// The setup dialog: the same phases the row and the Codes card show, a count
/// once the server has listed the set, and Cancel as the only way to stop.
class _OfflineSetupDialog extends ConsumerWidget {
  const _OfflineSetupDialog();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final source = ref.watch(offlineSetupSource);
    final state = ref.watch(offlineSetup);
    final running = switch (state.phase) {
      OfflineSetupPhase.verifying ||
      OfflineSetupPhase.listing ||
      OfflineSetupPhase.downloading ||
      OfflineSetupPhase.saving => true,
      _ => false,
    };
    // A request that has not reached its first stage is starting, not the last
    // run's outcome. The dialog opens on the tap, while the passkey prompt is
    // still waiting, so reading the stored state here said "Offline codes are
    // ready" before anything had been set up (his a1.50 report).
    final starting = !running && source.pending;
    final phase = starting ? OfflineSetupPhase.verifying : state.phase;
    final busy = running || starting;
    final codes = state.codes;
    final total = state.total;
    final (title, body) = switch (phase) {
      OfflineSetupPhase.idle || OfflineSetupPhase.verifying => (
        'Setting up offline codes',
        'Verifying this device and its offline key.',
      ),
      OfflineSetupPhase.listing => (
        'Setting up offline codes',
        codes == null
            ? 'Getting your codes ready.'
            : 'Getting your $codes ${codes == 1 ? 'code' : 'codes'} ready.',
      ),
      OfflineSetupPhase.downloading => (
        'Setting up offline codes',
        total == null
            ? 'Downloading your codes.'
            : 'Downloaded $codes of $total ${total == 1 ? 'code' : 'codes'}.',
      ),
      OfflineSetupPhase.saving => (
        'Setting up offline codes',
        'Saving your codes on this device.',
      ),
      OfflineSetupPhase.waiting => (
        'Setting up offline codes',
        'Still working. This can take a moment.',
      ),
      OfflineSetupPhase.on => (
        'Offline codes are ready',
        'This device can now generate its codes without a connection.',
      ),
      OfflineSetupPhase.failed => (
        'Offline setup did not finish',
        state.message ?? 'Try again when connected.',
      ),
      OfflineSetupPhase.cancelled => (
        'Setup cancelled',
        'Nothing was saved on this device.',
      ),
    };
    // One width for every state: a dialog that resizes as the setup moves
    // between phases moves under the reader's eyes (his a1.50 report).
    final width = (MediaQuery.sizeOf(context).width - 80).clamp(240.0, 420.0);
    return AlertDialog(
      key: const Key('offline-setup-dialog'),
      title: Text(title),
      content: SizedBox(
        width: width,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(body),
            if (busy) ...[
              const SizedBox(height: 16),
              const LinearProgressIndicator(
                key: Key('offline-setup-progress'),
                semanticsLabel: 'Offline setup progress',
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (busy)
          TextButton(
            key: const Key('offline-setup-cancel'),
            onPressed: () {
              // Cancel is the only thing that stops setup; closing is not.
              ref.read(offlineSetupSource).cancel();
              Navigator.of(context).pop();
            },
            child: const Text('Cancel'),
          )
        else
          TextButton(
            key: const Key('offline-setup-close'),
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
      ],
    );
  }
}

/// Whether this row is turning offline codes on right now. It holds the row
/// loading from the tap until the switch reads on, and it was the widget's own
/// field, so nothing else could see it (app#669).
final offlineRowEnabling = NotifierProvider<OfflineRowEnabling, bool>(
  OfflineRowEnabling.new,
);

class OfflineRowEnabling extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool value) {
    if (state == value) return;
    state = value;
  }
}
