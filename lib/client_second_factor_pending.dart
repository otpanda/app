import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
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
      out.add(
        ClientApprovalRequest(
          id,
          List<String>.unmodifiable(c.cast<String>()),
          ms,
        ),
      );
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

class ClientSecondFactorPending extends StatelessWidget {
  const ClientSecondFactorPending({
    super.key,
    required this.approver,
    required this.realtime,
  });
  final ClientApprovalBridge approver;
  final RealtimeBridge realtime;

  @override
  Widget build(BuildContext context) => _ClientApprovalScope(
    key: ValueKey((approver, realtime)),
    approver: approver,
    realtime: realtime,
  );
}

class _ClientApprovalScope extends StatefulWidget {
  const _ClientApprovalScope({
    super.key,
    required this.approver,
    required this.realtime,
  });
  final ClientApprovalBridge approver;
  final RealtimeBridge realtime;

  @override
  State<_ClientApprovalScope> createState() => _State();
}

typedef _ClientApprovalView = ({
  List<ClientApprovalRequest> requests,
  ({String message, OtpNoticeSeverity severity})? notice,
  bool refreshFailed,
  Set<String> busy,
});

final _clientApprovalPresentation =
    NotifierProvider<_ClientApprovalPresentation, _ClientApprovalView>(
      _ClientApprovalPresentation.new,
    );

final class _ClientApprovalPresentation extends Notifier<_ClientApprovalView> {
  @override
  _ClientApprovalView build() =>
      (requests: const [], notice: null, refreshFailed: false, busy: const {});

  void refresh(List<ClientApprovalRequest>? requests) => state = (
    requests: requests == null ? state.requests : List.unmodifiable(requests),
    notice: state.notice,
    refreshFailed: requests == null,
    busy: state.busy,
  );

  bool hasMatch(ClientApprovalRequest r) => state.requests.any(
    (q) =>
        q.pendingId == r.pendingId &&
        q.choices.join(',') == r.choices.join(','),
  );

  bool begin(ClientApprovalRequest r) {
    if (state.busy.contains(r.pendingId) || !hasMatch(r)) return false;
    _setBusy({...state.busy, r.pendingId});
    return true;
  }

  void finish(String id) => _setBusy({...state.busy}..remove(id));

  void _setBusy(Set<String> busy) => state = (
    requests: state.requests,
    notice: state.notice,
    refreshFailed: state.refreshFailed,
    busy: Set.unmodifiable(busy),
  );

  void show(
    String? message, [
    OtpNoticeSeverity severity = OtpNoticeSeverity.info,
  ]) => state = (
    requests: state.requests,
    notice: message == null ? null : (message: message, severity: severity),
    refreshFailed: state.refreshFailed,
    busy: state.busy,
  );
}

class _State extends State<_ClientApprovalScope> with WidgetsBindingObserver {
  final _providers = ProviderContainer();
  _ClientApprovalPresentation get _view =>
      _providers.read(_clientApprovalPresentation.notifier);
  _ClientApprovalView get _state =>
      _providers.read(_clientApprovalPresentation);
  void Function()? stop;
  Timer? refetch;
  Completer<void>? _reads;
  bool _choosing = false;
  bool disposed = false, again = false, foreground = true;
  int generation = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    foreground =
        lifecycle == null ||
        lifecycle == AppLifecycleState.resumed ||
        lifecycle == AppLifecycleState.inactive;
    // The retired scope releases its realtime listener before a replacement
    // mounts a new one, including when both use the same adapter.
    scheduleMicrotask(() {
      if (mounted && !disposed && foreground && stop == null) listen();
    });
  }

  void _unlisten() {
    ++generation;
    refetch?.cancel();
    final cancel = stop;
    stop = null;
    cancel?.call();
  }

  void listen() {
    _unlisten();
    final active = generation;
    stop = widget.realtime.realtimeSubscribe((reason) {
      if (generation == active &&
          (reason == 'changed' || reason == 'connect')) {
        unawaited(load());
      }
    });
    unawaited(load());
  }

  Future<void> load() async {
    if (disposed || !foreground) return;
    final active = _reads;
    if (active != null) {
      again = true;
      return active.future;
    }
    final done = _reads = Completer<void>();
    try {
      do {
        again = false;
        final current = generation;
        List<ClientApprovalRequest>? rows;
        try {
          rows = ClientApprovalRequest.parse(
            await widget.approver.clientApproval('status'),
          );
        } catch (_) {
          // Keep the last live rows while the status cannot be confirmed.
        }
        if (mounted && !disposed && foreground && current == generation) {
          _view.refresh(rows);
          refetch?.cancel();
          final delay = rows == null
              ? const Duration(seconds: 15)
              : rows.isEmpty
              ? null
              : _refetchDelay(rows);
          if (delay != null) {
            refetch = Timer(delay, () {
              if (generation == current) unawaited(load());
            });
          }
        }
      } while (again && !disposed && foreground);
    } finally {
      _reads = null;
      done.complete();
    }
  }

  Duration _refetchDelay(List<ClientApprovalRequest> rows) {
    final soonest = rows
        .map((r) => r.expiresInMs)
        .reduce((a, b) => a < b ? a : b);
    return Duration(milliseconds: soonest < 1000 ? 1000 : soonest + 500);
  }

  Future<void> decide(ClientApprovalRequest r, String? number) async {
    final current = generation;
    if (!mounted || !foreground || !_view.begin(r)) return;
    try {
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
      switch (result) {
        case 'approved':
          _view.show(
            'Approved. The other device will sign in.',
            OtpNoticeSeverity.success,
          );
        case 'denied':
          if (number == null) {
            _view.show('Request denied.');
          } else {
            _view.show(
              'Wrong number. The request was denied.',
              OtpNoticeSeverity.warning,
            );
          }
        default:
          _view.show(null);
      }
      // The load coalescer waits for the trailing status read if a poll was
      // already in flight. An uncertain command no longer interprets old rows
      // as post-decision confirmation.
      await load();
      if (!mounted || generation != current || result != 'error') return;
      final view = _state;
      final still = view.requests.any((q) => q.pendingId == r.pendingId);
      if (view.refreshFailed) {
        _view.show(
          'Could not reach the server to confirm the result. Check your connection.',
          OtpNoticeSeverity.error,
        );
      } else if (still) {
        _view.show(
          'Could not confirm the decision. The request is still waiting; try again.',
          OtpNoticeSeverity.error,
        );
      } else {
        _view.show('This request is no longer pending.');
      }
    } finally {
      if (mounted) _view.finish(r.pendingId);
    }
  }

  Future<void> open(ClientApprovalRequest r) async {
    if (!mounted ||
        !foreground ||
        _choosing ||
        !_view.hasMatch(r) ||
        _state.busy.contains(r.pendingId)) {
      return;
    }
    final current = generation;
    _choosing = true;
    String? pick;
    try {
      pick = await showDialog<String?>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text(
            'Which number is on the other screen?',
            textAlign: TextAlign.center,
          ),
          content: SizedBox(
            width: double.maxFinite,
            height: 80,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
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
    } finally {
      _choosing = false;
    }
    if (pick == null || !mounted || current != generation) return;
    await decide(r, pick.isEmpty ? null : pick);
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
      builder: (context, ref, _) =>
          _build(ref.watch(_clientApprovalPresentation)),
    ),
  );

  Widget _build(_ClientApprovalView view) => Column(
    children: [
      if (view.refreshFailed)
        const Padding(
          padding: EdgeInsets.only(bottom: 8),
          child: OtpNotice(
            key: ValueKey('client-approval-refresh-failed'),
            severity: OtpNoticeSeverity.warning,
            message: 'Could not refresh sign-in requests. Retrying.',
            dismiss: OtpNoticeDismiss.manual,
          ),
        ),
      if (view.notice case final notice?)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: OtpNotice(
            key: const ValueKey('client-approval-notice'),
            severity: notice.severity,
            message: notice.message,
            dismiss: OtpNoticeDismiss.manual,
            onDismiss: () {
              if (mounted) _view.show(null);
            },
          ),
        ),
      for (final r in view.requests)
        LayoutBuilder(
          key: ValueKey('client-approval-${r.pendingId}'),
          builder: (context, box) {
            final actions = [
              TextButton(
                key: const ValueKey('card-deny'),
                onPressed: view.busy.contains(r.pendingId)
                    ? null
                    : () => decide(r, null),
                child: const Text('Deny'),
              ),
              FilledButton(
                key: const ValueKey('card-approve'),
                onPressed: view.busy.contains(r.pendingId)
                    ? null
                    : () => open(r),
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
