import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'browser_session_contract.dart';
import 'native/native_phone_approver.dart';
import 'phone_signin_qr.dart';
import 'phone_signin_scanner.dart';

/// Authenticated phone Home catches up on every realtime connection or hint.
/// IDs are not approval authority. Presentation and decision recheck the bound
/// session, and no number or account fact comes from the socket.
class PhoneSigninPending extends StatefulWidget {
  const PhoneSigninPending({
    super.key,
    required this.approver,
    required this.realtime,
  });
  final NativePhoneApprover approver;
  final RealtimeBridge realtime;
  @override
  State<PhoneSigninPending> createState() => _State();
}

class _State extends State<PhoneSigninPending> with WidgetsBindingObserver {
  List<String> requests = [];
  void Function()? stop;
  bool loading = false, disposed = false, again = false, foreground = true;
  int generation = 0;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    listen();
  }

  void listen() {
    stop?.call();
    stop = widget.realtime.realtimeSubscribe((reason) {
      if (reason == 'changed' || reason == 'connect') unawaited(load());
    });
    unawaited(load());
  }

  Future<void> load() async {
    if (disposed || !foreground) return;
    if (loading) {
      again = true;
      return;
    }
    final current = generation;
    loading = true;
    try {
      final rows = await widget.approver.pending();
      if (mounted && foreground && generation == current) {
        setState(() => requests = rows);
      }
    } catch (_) {
      if (mounted && generation == current) setState(() => requests = []);
    } finally {
      loading = false;
      if (again && !disposed && foreground) {
        again = false;
        unawaited(load());
      }
    }
  }

  Future<void> open(String id) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PhoneSigninScanner(
          initialRequest: PhoneSigninQr(id, ''),
          onScan: (q) => widget.approver.presentation(q.requestId),
          onDecide: widget.approver.decide,
        ),
      ),
    );
    if (mounted) await load();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      foreground = true;
      listen();
    } else if (state != AppLifecycleState.inactive) {
      foreground = false;
      generation++;
      stop?.call();
      stop = null;
    }
  }

  @override
  void dispose() {
    disposed = true;
    stop?.call();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      for (final id in requests)
        ListTile(
          leading: const Icon(Icons.phonelink_lock),
          title: const Text('A device is waiting to sign in'),
          subtitle: const Text('Review the number before approving.'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => open(id),
        ),
    ],
  );
}
