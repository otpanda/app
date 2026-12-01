import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import 'browser_session_contract.dart';
import 'otp_notice.dart';

/// One request a signed-in client may decide. The server decides eligibility
/// and expiry; this client never hides a row by comparing an absolute time to
/// the device clock. [expiresInMs] is server-relative, used only to schedule a
/// refetch.
class ClientApprovalRequest {
  const ClientApprovalRequest(this.pendingId, this.choices, this.expiresInMs);
  final String pendingId;
  final List<String> choices;
  final int expiresInMs;

  static List<ClientApprovalRequest> parse(String body) {
    final v = jsonDecode(body);
    final rows = v is Map ? v['pending'] : null;
    if (rows is! List) return const [];
    final out = <ClientApprovalRequest>[];
    for (final r in rows) {
      if (r is! Map) continue;
      final id = r['pendingId'], c = r['choices'], ms = r['expiresInMs'];
      if (id is! String ||
          id.isEmpty ||
          id.length > 128 ||
          c is! List ||
          c.length != 3 ||
          c.any((n) => n is! String || !RegExp(r'^[1-9][0-9]$').hasMatch(n)) ||
          c.toSet().length != 3 ||
          ms is! int) {
        continue;
      }
      out.add(ClientApprovalRequest(id, c.cast<String>(), ms));
    }
    return out;
  }
}

/// Home card above everything else (same slot as phone sign-in requests):
/// "Someone is signing in", Approve or Deny, then pick the number shown on the
/// requesting screen. Refetches on realtime 'changed'/'connect', app resume and
/// a timer at the earliest server-relative expiry. In-app only: no claim is made
/// about delivery while the app is closed.
/// Below this width the request card stacks its buttons under the text.
const _wideCard = 520.0;

class ClientSecondFactorPending extends StatefulWidget {
  const ClientSecondFactorPending({
    super.key,
    required this.approver,
    required this.realtime,
  });
  final ClientApprovalBridge approver;
  final RealtimeBridge realtime;
  @override
  State<ClientSecondFactorPending> createState() => _State();
}

class _State extends State<ClientSecondFactorPending>
    with WidgetsBindingObserver {
  List<ClientApprovalRequest> requests = [];
  void Function()? stop;
  Timer? refetch;
  bool loading = false, disposed = false, again = false, foreground = true;
  int generation = 0;
  String? notice;
  OtpNoticeSeverity noticeSeverity = OtpNoticeSeverity.info;
  bool refreshFailed = false;
  @override
  void didUpdateWidget(ClientSecondFactorPending old) {
    super.didUpdateWidget(old);
    // A replaced approver (account switch, new session) must never keep the old
    // account's rows or callbacks: drop rows, invalidate in-flight loads, resubscribe.
    if (!identical(old.approver, widget.approver) ||
        !identical(old.realtime, widget.realtime)) {
      generation++;
      refetch?.cancel();
      requests = [];
      notice = null;
      refreshFailed = false;
      loading = false;
      again = false;
      listen();
    }
  }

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
      final rows = ClientApprovalRequest.parse(
        await widget.approver.clientApproval('status'),
      );
      if (mounted && foreground && generation == current) {
        setState(() {
          requests = rows;
          refreshFailed = false;
        });
        refetch?.cancel();
        if (rows.isNotEmpty) {
          final soonest = rows
              .map((r) => r.expiresInMs)
              .reduce((a, b) => a < b ? a : b);
          refetch = Timer(
            Duration(milliseconds: soonest < 1000 ? 1000 : soonest + 500),
            () => unawaited(load()),
          );
        }
      }
    } catch (_) {
      // Keep the rows already shown: a failed refresh must not silently drop a
      // live request. Mark it, and retry soon without changing anything.
      if (mounted && generation == current) {
        setState(() => refreshFailed = true);
        refetch?.cancel();
        refetch = Timer(const Duration(seconds: 15), () => unawaited(load()));
      }
    } finally {
      if (generation == current) loading = false;
      if (again && !disposed && foreground) {
        again = false;
        unawaited(load());
      }
    }
  }

  Future<void> decide(ClientApprovalRequest r, String? number) async {
    final current = generation;
    String result;
    try {
      result = await widget.approver.clientApproval(
        number == null ? 'deny' : 'approve',
        r.pendingId,
        number ?? '',
      );
    } catch (_) {
      result = 'error';
    }
    if (!mounted || generation != current) return;
    // An unknown outcome is never presented as expired or denied: refetch and
    // say only what the server shows.
    setState(() {
      notice = switch (result) {
        'approved' => 'Approved. The other device will sign in.',
        'denied' =>
          number == null
              ? 'Request denied.'
              : 'Wrong number. The request was denied.',
        _ => null,
      };
      noticeSeverity = switch (result) {
        'approved' => OtpNoticeSeverity.success,
        'denied' when number != null => OtpNoticeSeverity.warning,
        _ => OtpNoticeSeverity.info,
      };
    });
    await load();
    if (!mounted || generation != current) return;
    if (result == 'error') {
      final still = requests.any((q) => q.pendingId == r.pendingId);
      setState(() {
        notice = still
            ? 'Could not reach the server. The request is still waiting; try again.'
            : refreshFailed
            ? 'Could not confirm the result. Check your connection.'
            : 'This request is no longer pending.';
        noticeSeverity = still || refreshFailed
            ? OtpNoticeSeverity.error
            : OtpNoticeSeverity.info;
      });
    }
  }

  Future<void> open(ClientApprovalRequest r) async {
    final pick = await showDialog<String?>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text(
          'Which number is on the other screen?',
          textAlign: TextAlign.center,
        ),
        content: SizedBox(
          width: double.maxFinite,
          child: Row(
            children: [
              for (var k = 0; k < r.choices.length; k++) ...[
                if (k > 0) const SizedBox(width: 8),
                Expanded(
                  child: FilledButton(
                    key: ValueKey('choice-${r.choices[k]}'),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 72),
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                    ),
                    onPressed: () => Navigator.of(c).pop(r.choices[k]),
                    // One line always: shrink the digits rather than wrap.
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        r.choices[k],
                        maxLines: 1,
                        softWrap: false,
                        style: const TextStyle(
                          fontSize: 36,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('deny-request'),
            onPressed: () => Navigator.of(c).pop(''),
            child: const Text('Deny'),
          ),
        ],
      ),
    );
    if (pick == null) return;
    await decide(r, pick.isEmpty ? null : pick);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      foreground = true;
      listen();
    } else if (state != AppLifecycleState.inactive) {
      foreground = false;
      generation++;
      refetch?.cancel();
      stop?.call();
      stop = null;
    }
  }

  @override
  void dispose() {
    disposed = true;
    refetch?.cancel();
    stop?.call();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      if (refreshFailed)
        const Padding(
          padding: EdgeInsets.only(bottom: 8),
          child: OtpNotice(
            key: ValueKey('client-approval-refresh-failed'),
            severity: OtpNoticeSeverity.warning,
            message: 'Could not refresh sign-in requests. Retrying.',
            dismiss: OtpNoticeDismiss.persistent,
          ),
        ),
      if (notice != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: OtpNotice(
            key: const ValueKey('client-approval-notice'),
            severity: noticeSeverity,
            message: notice!,
            dismiss: OtpNoticeDismiss.manual,
            onDismiss: () => setState(() => notice = null),
          ),
        ),
      for (final r in requests)
        LayoutBuilder(
          key: ValueKey('client-approval-${r.pendingId}'),
          builder: (context, box) {
            final actions = [
              TextButton(
                key: const ValueKey('card-deny'),
                onPressed: () => decide(r, null),
                child: const Text('Deny'),
              ),
              FilledButton(
                key: const ValueKey('card-approve'),
                onPressed: () => open(r),
                child: const Text('Approve'),
              ),
            ];
            const title = Text('Someone is signing in to your account');
            const subtitle = Text('Approve only if you started it.');
            if (box.maxWidth >= _wideCard) {
              return ListTile(
                leading: const Icon(Icons.login),
                title: title,
                subtitle: subtitle,
                trailing: Wrap(spacing: 8, children: actions),
              );
            }
            // Narrow: the text gets the full row and the buttons sit below it,
            // so nothing is squeezed into a one-word column.
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: EdgeInsets.only(top: 2, right: 16),
                        child: Icon(Icons.login),
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [title, SizedBox(height: 2), subtitle],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 8,
                      runSpacing: 4,
                      children: actions,
                    ),
                  ),
                ],
              ),
            );
          },
        ),
    ],
  );
}
