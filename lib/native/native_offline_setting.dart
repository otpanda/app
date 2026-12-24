import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../account_security/scoped_read.dart';
import '../otp_notice.dart';
import 'native_offline_enrollment.dart';
import 'native_offline_setup_dialog.dart';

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
    this.runOfflineSetup,
    this.readinessChanges,
    this.readinessIdentity,
    this.pendingOfflineWork,
    this.pendingOfflineKeys,
    this.discardPendingOfflineWork,
    this.captureDisable,
    this.canSetUp = true,
    this.canDisable = true,
  });
  final NativeOfflineEnrollment enrollment;

  /// The Android host can use the atomic setup dialog once its native and
  /// API receiver are qualified. Older hosts retain the existing behavior.
  final NativeOfflineSetupWork? runOfflineSetup;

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

  @override
  Widget build(BuildContext context) =>
      ProviderScope(child: _NativeOfflineView(config: this));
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

typedef _ReadinessProof = ({String owner, bool ready});

typedef _RowState = ({
  String? owner,
  bool busy,
  bool inSetupDialog,
  bool enabled,
  bool confirmed,
  bool eraseUnknown,
  String? message,
});

final class _OfflineRow extends Notifier<_RowState> {
  _OfflineRow(this.enrollment);
  final NativeOfflineEnrollment enrollment;
  int _toggle = 0;
  bool _inSetupDialog = false;
  bool _refreshQueued = false;

  _RowState _snapshot() => (
    owner: enrollment.owner,
    busy: enrollment.busy || _toggle != 0,
    inSetupDialog: _inSetupDialog,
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

  Future<void> toggle(
    Future<void> Function() action, {
    bool inSetupDialog = false,
  }) async {
    if (_toggle != 0 || enrollment.busy) return;
    _toggle++;
    _inSetupDialog = inSetupDialog;
    state = _snapshot();
    try {
      await action();
    } finally {
      _toggle--;
      _inSetupDialog = false;
      if (ref.mounted) state = _snapshot();
    }
  }
}

class _NativeOfflineSettingState extends ConsumerState<_NativeOfflineView> {
  NativeOfflineSetting get config => widget.config;
  late NotifierProvider<_OfflineRow, _RowState> _rowProvider;
  late NotifierProvider<
    ScopedAccountRead<_ReadinessProof?>,
    ScopedReadState<_ReadinessProof?>
  >
  _readyProvider;
  bool _refreshQueued = false;

  @override
  void initState() {
    super.initState();
    config.readinessChanges?.addListener(_changed);
    config.enrollment.addListener(_changed);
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
    if (newEnrollment) _bindRow();
    if (newEnrollment ||
        newSource ||
        prior.readinessIdentity != config.readinessIdentity) {
      _bindReadiness();
    }
  }

  @override
  void dispose() {
    config.readinessChanges?.removeListener(_changed);
    config.enrollment.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (_refreshQueued) return;
    _refreshQueued = true;
    scheduleMicrotask(() {
      _refreshQueued = false;
      if (mounted) unawaited(ref.read(_readyProvider.notifier).refresh());
    });
  }

  Future<void> _turnOn() async {
    final enrollment = config.enrollment;
    final owner = enrollment.owner;
    final row = _rowProvider;
    final runSetup = config.runOfflineSetup;
    await ref.read(row.notifier).toggle(() async {
      if (runSetup != null) {
        await showNativeOfflineSetupDialog(context, (transfer) async {
          final result = await runSetup(transfer);
          if ((result != NativeOfflineSetupResult.ready &&
                  result != NativeOfflineSetupResult.emptyEnabled) ||
              transfer.cancelled) {
            return result;
          }
          bool current() =>
              mounted &&
              identical(row, _rowProvider) &&
              enrollment.owner == owner &&
              enrollment.confirmed &&
              enrollment.enabled &&
              !enrollment.eraseUnknown;
          if (!current()) return NativeOfflineSetupResult.unconfirmed;
          final proof = _readyProvider;
          await ref.read(proof.notifier).refresh();
          if (!current() || !identical(proof, _readyProvider)) {
            return NativeOfflineSetupResult.unconfirmed;
          }
          final checked = ref.read(proof).value;
          return checked?.owner == owner && checked?.ready == true
              ? result
              : NativeOfflineSetupResult.unconfirmed;
        });
        return;
      }
      await enrollment.setUp();
      if (!mounted ||
          !identical(row, _rowProvider) ||
          enrollment.owner != owner ||
          !enrollment.confirmed ||
          !enrollment.enabled ||
          enrollment.eraseUnknown) {
        return;
      }
      // Enrollment is not proof that saved codes are already readable. Keep
      // the user-initiated spinner through one scoped read, without waiting
      // indefinitely for native discovery. Later catalog events still read.
      await ref
          .read(_readyProvider.notifier)
          .refresh()
          .timeout(const Duration(seconds: 3), onTimeout: () {});
    }, inSetupDialog: runSetup != null);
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

  @override
  Widget build(BuildContext context) {
    final enrollment = ref.watch(_rowProvider);
    final checked = ref.watch(_readyProvider);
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
    final showSpinner = enrollment.busy && !enrollment.inSetupDialog;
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
    final ValueChanged<bool>? onChanged =
        enrollment.busy ||
            enrollment.owner == null ||
            enrollment.eraseUnknown ||
            (on ? !config.canDisable : !config.canSetUp)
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
                  key: showSpinner ? null : toggleKey,
                  contentPadding: EdgeInsets.zero,
                  enabled: showSpinner || onChanged != null,
                  onTap: onChanged == null ? null : () => onChanged(!on),
                  title: title,
                  subtitle: Row(
                    children: [
                      const Expanded(child: subtitle),
                      SizedBox(width: gap.clamp(0.0, double.infinity)),
                      if (showSpinner)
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
            return showSpinner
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
        if (enrollment.eraseUnknown && !enrollment.busy)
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
