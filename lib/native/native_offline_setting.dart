import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../otp_notice.dart';
import 'native_offline_enrollment.dart';

/// One yes/no answer to "can this device genuinely generate codes offline?",
/// and the control for it. On means the catalog check the Codes notice uses
/// says every managed entry has a usable key on this device. Turning it on
/// runs the existing verified setup and only shows On once codes are usable.
/// Turning it off deletes this device's offline copies locally, without
/// waiting for the server; cloud originals and other devices are untouched.
class NativeOfflineSetting extends StatefulWidget {
  const NativeOfflineSetting({
    super.key,
    required this.enrollment,
    this.readiness,
    this.readinessChanges,
    this.pendingOfflineWork,
    this.pendingOfflineKeys,
    this.discardPendingOfflineWork,
    this.captureDisable,
    this.canSetUp = true,
    this.canDisable = true,
  });
  final NativeOfflineEnrollment enrollment;

  /// Catalog readiness for the current owner, shared with the Codes notice.
  /// A null result means the catalog could not be checked. An already checked
  /// value stays available for this exact widget scope; unknown never sets On.
  final Future<bool?> Function(String owner)? readiness;

  /// Notifies when the inputs to [readiness] may have changed.
  final Listenable? readinessChanges;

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
  State<NativeOfflineSetting> createState() => _NativeOfflineSettingState();
}

class _NativeOfflineSettingState extends State<NativeOfflineSetting> {
  bool? _ready;
  String? _readyOwner;
  int _epoch = 0;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    widget.readinessChanges?.addListener(_changed);
    widget.enrollment.addListener(_changed);
    _changed();
  }

  @override
  void didUpdateWidget(NativeOfflineSetting old) {
    super.didUpdateWidget(old);
    if (!identical(old.readinessChanges, widget.readinessChanges) ||
        !identical(old.enrollment, widget.enrollment)) {
      old.readinessChanges?.removeListener(_changed);
      old.enrollment.removeListener(_changed);
      widget.readinessChanges?.addListener(_changed);
      widget.enrollment.addListener(_changed);
      _changed();
    }
  }

  @override
  void dispose() {
    widget.readinessChanges?.removeListener(_changed);
    widget.enrollment.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    _epoch++;
    _read();
  }

  void _read() {
    final read = widget.readiness;
    final owner = widget.enrollment.owner;
    if (read == null || owner == null || !widget.enrollment.confirmed) {
      if (_ready != null || _readyOwner != null) {
        setState(() {
          _ready = null;
          _readyOwner = null;
        });
      }
      return;
    }
    if (_busy) return;
    _busy = true;
    final epoch = _epoch;
    unawaited(
      Future.sync(() => read(owner))
          .then((ready) {
            if (ready != null &&
                mounted &&
                epoch == _epoch &&
                widget.enrollment.owner == owner &&
                (ready != _ready || owner != _readyOwner)) {
              setState(() {
                _ready = ready;
                _readyOwner = owner;
              });
            }
          })
          .catchError((Object _) {})
          .whenComplete(() {
            _busy = false;
            // Coalesce a change that arrived during this catalog read.
            if (mounted && epoch != _epoch) _read();
          }),
    );
  }

  /// Confirmed setup alone never sets On. A transient recheck cannot flip a
  /// previously checked switch for the same owner and workspace.
  bool get _on =>
      widget.enrollment.confirmed &&
      widget.enrollment.enabled &&
      _readyOwner == widget.enrollment.owner &&
      _ready == true;

  Future<void> _turnOff() async {
    final capture = widget.captureDisable;
    final proof = capture == null ? null : await capture();
    if (!mounted || (capture != null && proof == null)) return;
    final pending = widget.pendingOfflineWork?.call() ?? 0;
    final keys = widget.pendingOfflineKeys?.call() ?? false;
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
    if (choice == null || !mounted) return;
    if (proof != null && !proof.current()) return;
    await widget.enrollment.disable(
      proof: proof,
      discard: choice == 'discard'
          ? (widget.discardPendingOfflineWork ?? () async => false)
          : null,
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.enrollment,
    builder: (context, _) {
      final enrollment = widget.enrollment;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            key: const Key('offline-setting-toggle'),
            contentPadding: EdgeInsets.zero,
            title: const Text('Offline authenticator codes'),
            subtitle: const Text(
              'Your own saved authenticator codes can work without a connection. Shared codes expire normally. This device keeps an encrypted local copy protected by the operating system.',
            ),
            value: _on,
            onChanged:
                enrollment.owner == null ||
                    enrollment.busy ||
                    enrollment.eraseUnknown ||
                    (_on ? !widget.canDisable : !widget.canSetUp)
                ? null
                : (on) => on ? enrollment.setUp() : _turnOff(),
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
                onPressed: enrollment.refresh,
                child: const Text('Check offline status'),
              ),
            ),
        ],
      );
    },
  );
}
