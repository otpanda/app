import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'native/native_phone_requester.dart';
import 'native/native_auth.dart';
import 'phone_signin_requester_presentation.dart';
import 'transfer/qr_view.dart';

/// Shared requester page. The root owns authenticated session adoption and the
/// foreground-only status watch. Disposing this page stops the watch first.
class PhoneSigninRequesterPage extends StatefulWidget {
  const PhoneSigninRequesterPage({
    super.key,
    required this.start,
    required this.restart,
    required this.claim,
    required this.watch,
  });
  final Future<NativePhoneRequest> Function() start;
  final Future<void> Function() restart, claim;
  final void Function() Function(void Function(String, NativePhoneRequest?))
  watch;
  @override
  State<PhoneSigninRequesterPage> createState() => _State();
}

class _State extends State<PhoneSigninRequesterPage>
    with WidgetsBindingObserver {
  final _providers = ProviderContainer();
  PhoneRequesterPresentation get _view =>
      _providers.read(phoneRequesterPresentation.notifier);
  PhoneRequesterView get _state => _providers.read(phoneRequesterPresentation);
  // Only the QR widget gets the rendezvous payload, never a provider state.
  String? _qr;
  static const _terminal = {
    'denied',
    'expired',
    'restart-required',
    'update-required',
  };
  void Function()? stop;
  int _watchEpoch = 0;
  bool _foreground = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    scheduleMicrotask(() => unawaited(begin()));
  }

  void _stopWatch() {
    ++_watchEpoch;
    final cancel = stop;
    stop = null;
    cancel?.call();
  }

  Future<void> begin() async {
    if (!mounted || !_view.start(preparing: true)) return;
    _qr = null;
    _stopWatch();
    try {
      final value = await widget.start();
      if (!mounted) return;
      _qr = value.qr;
      _view.show('pending', newQr: true);
      if (_foreground) watch();
    } on NativeAuthException catch (e) {
      if (mounted) {
        const known = {
          'phone_update_required',
          'phone_server_update_required',
          'phone_clock_unavailable',
          'phone_request_refused',
          'protocol',
          'phone_expired',
          'phone_key_changed',
          'phone_pending_unreadable',
        };
        _view.show(
          const {
                'phone_update_required',
                'phone_server_update_required',
              }.contains(e.kind)
              ? 'update-required'
              : const {
                  'phone_clock_unavailable',
                  'phone_request_refused',
                }.contains(e.kind)
              ? 'begin-retry'
              : 'restart-required',
          failureCode: known.contains(e.kind)
              ? e.kind
              : 'phone_start_unavailable',
        );
      }
    } catch (_) {
      if (mounted) {
        _view.show('restart-required', failureCode: 'phone_start_unavailable');
      }
    } finally {
      if (mounted) _view.finish();
    }
  }

  void watch() {
    if (!mounted || !_foreground) return;
    _stopWatch();
    final epoch = _watchEpoch;
    var registering = true;
    void apply(String next, NativePhoneRequest? value) {
      if (!mounted || !_foreground || epoch != _watchEpoch) return;
      if (value != null) _qr = value.qr;
      _view.show(next, newQr: value != null);
      if (next == 'approved') unawaited(adopt());
    }

    final cancel = widget.watch((next, value) {
      // Install the stop function before a synchronous first result can adopt.
      if (registering) {
        scheduleMicrotask(() => apply(next, value));
      } else {
        apply(next, value);
      }
    });
    registering = false;
    if (mounted && epoch == _watchEpoch) {
      stop = cancel;
    } else {
      cancel();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground) {
      final view = _state;
      if (view.qrFrame != null &&
          ['pending', 'unavailable'].contains(view.status)) {
        watch();
      }
    } else {
      _stopWatch();
    }
  }

  Future<void> adopt() async {
    if (!mounted || !['approved', 'claim-retry'].contains(_state.status)) {
      return;
    }
    // No queued status may demote the authenticated state after completion.
    _stopWatch();
    _view.show('completing');
    try {
      await widget.claim();
      if (mounted) _view.show('complete');
    } on NativeAuthException catch (e) {
      if (mounted) {
        _view.show(
          const {
                'phone_identity_changed',
                'phone_key_changed',
                'phone_key_missing',
                'key_unavailable',
              }.contains(e.kind)
              ? 'restart-required'
              : 'claim-retry',
        );
      }
    } catch (_) {
      if (mounted) _view.show('claim-retry');
    }
  }

  Future<void> restart() async {
    if (!mounted ||
        !_terminal.contains(_state.status) ||
        !_view.start(preparing: false)) {
      return;
    }
    _stopWatch();
    try {
      await widget.restart();
    } catch (_) {
      if (mounted) _view.show('restart-required');
      return;
    } finally {
      if (mounted) _view.finish();
    }
    if (mounted) await begin();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopWatch();
    _qr = null;
    _providers.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _build(context, ref.watch(phoneRequesterPresentation)),
    ),
  );

  Widget _build(BuildContext context, PhoneRequesterView view) {
    final (:status, :failureCode, :busy, :qrFrame) = view;
    final qr = qrFrame == null ? null : _qr;
    final terminal = _terminal.contains(status);
    return Scaffold(
      appBar: AppBar(title: const Text('Sign in with your phone')),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListView(
              padding: const EdgeInsets.all(24),
              children: [
                if (status == 'starting' || status == 'completing')
                  const Center(child: CircularProgressIndicator()),
                Text(switch (status) {
                  'starting' => 'Preparing your sign-in...',
                  'completing' => 'Finishing sign-in...',
                  'complete' => 'You are signed in.',
                  'denied' =>
                    'This sign-in was denied. This device was not signed in.',
                  'expired' =>
                    'This sign-in has expired. Start again for a new code.',
                  'update-required' => 'This sign-in method needs an update. Update OTPanda on both devices, then try again.',
                  'restart-required' => 'This sign-in could not be resumed. Start again for a new code.',
                  'begin-retry' => 'Sign-in is temporarily unavailable. Your pending request is kept. Try again.',
                  'claim-retry' => 'Sign-in was approved but could not finish. Try again to resume the same sign-in.',
                  'unavailable' => 'Sign-in is temporarily unavailable. Your request is kept and will retry automatically.',
                  _ => 'On a device where you are signed in, open Settings, Accounts, Sign-in methods, then scan this code.',
                }),
                if (failureCode != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    'Reference: $failureCode',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
                if (status == 'begin-retry') ...[
                  const SizedBox(height: 24),
                  FilledButton(
                    onPressed: busy ? null : begin,
                    child: const Text('Try again'),
                  ),
                ],
                if (qr != null &&
                    !terminal &&
                    ![
                      'complete',
                      'completing',
                      'claim-retry',
                    ].contains(status)) ...[
                  const SizedBox(height: 24),
                  Center(child: QrView(qr, size: 264)),
                ],
                if (terminal) ...[
                  const SizedBox(height: 24),
                  FilledButton(
                    onPressed: busy ? null : restart,
                    child: const Text('Start again'),
                  ),
                ],
                if (status == 'claim-retry') ...[
                  const SizedBox(height: 24),
                  FilledButton(
                    onPressed: adopt,
                    child: const Text('Try again'),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
