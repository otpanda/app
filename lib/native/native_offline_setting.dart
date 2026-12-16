import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'native_offline_enrollment.dart';

/// Answers "can I use my codes offline?" from the same catalog readiness the
/// Codes notice uses. Setup stays an explicit action. OFF is unavailable until
/// the app can safely replace the retired workspace. No status line appears
/// without a positive answer: a confirmed enrollment alone only proves storage
/// was prepared, never that any key is saved and usable.
class NativeOfflineSetting extends StatefulWidget {
  const NativeOfflineSetting({
    super.key,
    required this.enrollment,
    this.readiness,
    this.readinessChanges,
  });
  final NativeOfflineEnrollment enrollment;

  /// Catalog readiness for the current owner, shared with the Codes notice.
  /// Null means this client exposes no offline readiness signal (web).
  final Future<bool> Function(String owner)? readiness;

  /// Notifies when the inputs to [readiness] may have changed.
  final Listenable? readinessChanges;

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
            if (mounted &&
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

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.enrollment,
    builder: (context, _) {
      final enrollment = widget.enrollment;
      final String? status;
      if (enrollment.confirmed &&
          _readyOwner == enrollment.owner &&
          _ready != null) {
        status = _ready!
            ? 'Offline codes are ready on this device.'
            : "Offline codes aren't ready on this device.";
      } else {
        status = null;
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text('Offline authenticator codes'),
            subtitle: Text(
              'Your own saved authenticator codes can work without a connection. Shared codes expire normally. This device keeps an encrypted local copy protected by the operating system.',
            ),
          ),
          if (enrollment.message != null)
            Text(
              enrollment.message!,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          if (enrollment.eraseUnknown && !enrollment.busy)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                onPressed: enrollment.refresh,
                child: const Text('Check offline status'),
              ),
            ),
          if (status != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                status,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ),
          if (!enrollment.eraseUnknown && !enrollment.confirmed)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                key: const Key('offline-setting-setup'),
                onPressed:
                    enrollment.owner == null ||
                        enrollment.busy ||
                        !enrollment.enabled
                    ? null
                    : enrollment.setUp,
                child: Text(
                  enrollment.busy ? 'Setting up...' : 'Set up on this device',
                ),
              ),
            ),
        ],
      );
    },
  );
}
