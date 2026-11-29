import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'native/native_phone_requester.dart';
import 'native/native_auth.dart';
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
  NativePhoneRequest? request;
  String status = 'starting';
  String? failureCode;
  bool busy = false, adopted = false, adopting = false;
  void Function()? stop;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(begin());
  }

  Future<void> begin() async {
    if (busy) return;
    setState(() {
      busy = true;
      failureCode = null;
      status = 'starting';
    });
    stop?.call();
    stop = null;
    try {
      final value = await widget.start();
      if (!mounted) return;
      setState(() {
        request = value;
        status = 'pending';
      });
      watch();
    } on NativeAuthException catch (e) {
      if (mounted) {
        setState(() {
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
          failureCode = known.contains(e.kind)
              ? e.kind
              : 'phone_start_unavailable';
          status =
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
              : 'restart-required';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          status = 'restart-required';
          failureCode = 'phone_start_unavailable';
        });
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void watch() {
    stop?.call();
    stop = widget.watch((next, value) {
      if (!mounted || adopted) return;
      setState(() {
        status = next;
        request = value ?? request;
      });
      if (next == 'approved') unawaited(adopt());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        !adopted &&
        !adopting &&
        request != null &&
        ['pending', 'unavailable'].contains(status)) {
      watch();
    } else if (state != AppLifecycleState.resumed) {
      stop?.call();
      stop = null;
    }
  }

  Future<void> adopt() async {
    if (adopted || adopting) return;
    adopting = true;
    // No queued status may demote the authenticated state after completion.
    stop?.call();
    stop = null;
    if (mounted) setState(() => status = 'completing');
    try {
      await widget.claim();
      adopted = true;
      if (mounted) setState(() => status = 'complete');
    } on NativeAuthException catch (e) {
      if (mounted) {
        setState(
          () => status =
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
      if (mounted) setState(() => status = 'claim-retry');
    } finally {
      adopting = false;
    }
  }

  Future<void> restart() async {
    if (busy) return;
    stop?.call();
    stop = null;
    setState(() => busy = true);
    try {
      await widget.restart();
    } catch (_) {
      if (mounted) setState(() => status = 'restart-required');
      return;
    } finally {
      if (mounted) setState(() => busy = false);
    }
    if (mounted) await begin();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    stop?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = request;
    final terminal = [
      'denied',
      'expired',
      'restart-required',
      'update-required',
    ].contains(status);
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
                if (p != null &&
                    !terminal &&
                    ![
                      'complete',
                      'completing',
                      'claim-retry',
                    ].contains(status)) ...[
                  const SizedBox(height: 24),
                  Center(child: QrView(p.qr, size: 264)),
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
