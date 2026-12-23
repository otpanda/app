import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'browser_session_contract.dart';
import 'native/native_phone_approver.dart';
import 'phone_signin_qr.dart';
import 'phone_signin_scanner.dart';

/// Authenticated phone Home catches up on every realtime connection or hint.
/// IDs are not approval authority. Presentation and decision recheck the bound
/// session, and no number or account fact comes from the socket.
class PhoneSigninPending extends StatelessWidget {
  const PhoneSigninPending({
    super.key,
    required this.approver,
    required this.realtime,
  });
  final NativePhoneApprover approver;
  final RealtimeBridge realtime;
  @override
  Widget build(BuildContext context) {
    final identity = approver.identity();
    return _PendingScope(
      key: ValueKey((approver, realtime, identity)),
      approver: approver,
      realtime: realtime,
      identity: identity,
    );
  }
}

final _pendingPhoneRows = NotifierProvider<_PendingPhoneRows, List<String>>(
  _PendingPhoneRows.new,
);

final class _PendingPhoneRows extends Notifier<List<String>> {
  @override
  List<String> build() => const [];

  void replace(List<String> rows) => state = List.unmodifiable(rows);
}

class _PendingScope extends StatefulWidget {
  const _PendingScope({
    super.key,
    required this.approver,
    required this.realtime,
    required this.identity,
  });

  final NativePhoneApprover approver;
  final RealtimeBridge realtime;
  final Object identity;

  @override
  State<_PendingScope> createState() => _State();
}

class _State extends State<_PendingScope> with WidgetsBindingObserver {
  final _providers = ProviderContainer();
  void Function()? stop;
  bool loading = false, disposed = false, again = false, foreground = true;
  int generation = 0;

  bool get _current =>
      !disposed && mounted && widget.approver.identity() == widget.identity;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    foreground =
        lifecycle == null ||
        lifecycle == AppLifecycleState.resumed ||
        lifecycle == AppLifecycleState.inactive;
    if (foreground) listen();
  }

  void _unlisten() {
    ++generation;
    final cancel = stop;
    stop = null;
    cancel?.call();
  }

  void listen() {
    _unlisten();
    final active = generation;
    stop = widget.realtime.realtimeSubscribe((reason) {
      if (active == generation &&
          (reason == 'changed' || reason == 'connect')) {
        unawaited(load());
      }
    });
    unawaited(load());
  }

  Future<void> load() async {
    if (!_current || !foreground) return;
    if (loading) {
      again = true;
      return;
    }
    final active = generation;
    loading = true;
    List<String> rows = const [];
    try {
      rows = await widget.approver.pending();
    } catch (_) {
      // Do not keep presenting an unconfirmed pending hint.
    } finally {
      // A callback may throw before returning a Future during the first build.
      await Future<void>.value();
      if (_current && foreground && generation == active) {
        _providers.read(_pendingPhoneRows.notifier).replace(rows);
      }
      loading = false;
      if (again && _current && foreground) {
        again = false;
        unawaited(load());
      }
    }
  }

  Future<void> open(String id) async {
    if (!_current ||
        !foreground ||
        !_providers.read(_pendingPhoneRows).contains(id)) {
      return;
    }
    final approver = widget.approver;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PhoneSigninScanner(
          initialRequest: PhoneSigninQr(id, ''),
          onScan: (q) async {
            if (!_current) throw StateError('session changed');
            return approver.presentation(q.requestId);
          },
          onDecide: (q, n) async {
            if (!_current) throw StateError('session changed');
            return approver.decide(q, n);
          },
        ),
      ),
    );
    if (_current) await load();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      foreground = true;
      listen();
    } else if (state != AppLifecycleState.inactive) {
      foreground = false;
      _unlisten();
    }
  }

  @override
  void dispose() {
    disposed = true;
    _unlisten();
    WidgetsBinding.instance.removeObserver(this);
    _providers.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) => Column(
        children: [
          for (final id in ref.watch(_pendingPhoneRows))
            ListTile(
              leading: const Icon(Icons.phonelink_lock),
              title: const Text('A device is waiting to sign in'),
              subtitle: const Text('Review the number before approving.'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => open(id),
            ),
        ],
      ),
    ),
  );
}
