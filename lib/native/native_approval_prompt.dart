import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../app_theme.dart';

import 'native_action_proof.dart';
import 'native_approval_routes.dart';

/// Pending approvals for an enrolled phone (inactive until wired). The text
/// comes from [approvalPrompt], the same function that feeds the OS prompt, so
/// what is read here is what the unlock vouches for. Display only.
class ApprovalListView extends StatefulWidget {
  const ApprovalListView({
    super.key,
    required this.status,
    required this.accountEmail,
    required this.clock,
    required this.onApprove,
    required this.onDismiss,
    this.busyChangeId,
    this.tick = const Duration(seconds: 15),
  });
  final ApprovalStatus status;
  final String accountEmail;

  /// Epoch ms now. Read on every build and every [tick], so ages move and
  /// expired rows disappear while the screen stays open.
  final int Function() clock;
  final void Function(ApprovalRow row) onApprove;

  /// Local only: hides the card on this phone. The server has no deny route,
  /// so the request stays open until it expires; nothing is sent.
  final void Function(ApprovalRow row) onDismiss;
  final String? busyChangeId;
  final Duration tick;

  @override
  State<ApprovalListView> createState() => _ApprovalListViewState();
}

typedef _DismissScope = ({String owner, String email});
typedef _ApprovalListInputs = ({
  ApprovalStatus status,
  String email,
  int Function() clock,
  Duration tick,
  String? busy,
});
typedef _ApprovalListFrame = ({int now, List<ApprovalRow> rows, String? busy});

final _locallyDismissed = NotifierProvider.autoDispose
    .family<_DismissedApprovals, Set<String>, _DismissScope>(
      _DismissedApprovals.new,
    );

final class _DismissedApprovals extends Notifier<Set<String>> {
  _DismissedApprovals(this.scope);
  final _DismissScope scope;
  @override
  Set<String> build() => const {};
  void hide(String id) => state = {...state, id};
}

final _approvalListFrame = Provider.autoDispose
    .family<_ApprovalListFrame, _ApprovalListInputs>((ref, input) {
      final dismissed = ref.watch(
        _locallyDismissed((owner: input.status.ownerId, email: input.email)),
      );
      final now = input.clock();
      final tick = Timer.periodic(input.tick, (_) => ref.invalidateSelf());
      ref.onDispose(tick.cancel);
      return (
        now: now,
        busy: input.busy,
        rows: [
          for (final row in input.status.pending)
            if (row.expiresAt > now && !dismissed.contains(row.changeId)) row,
        ],
      );
    });

class _ApprovalListViewState extends State<ApprovalListView> {
  final _providers = ProviderContainer();

  @override
  void dispose() {
    _providers.dispose();
    super.dispose();
  }

  _ApprovalListInputs get _inputs => (
    status: widget.status,
    email: widget.accountEmail,
    clock: widget.clock,
    tick: widget.tick,
    busy: widget.busyChangeId,
  );

  void _choose(
    _ApprovalListInputs shown,
    ApprovalRow row, {
    required bool dismiss,
  }) {
    if (!mounted || shown != _inputs || row.expiresAt <= widget.clock()) return;
    final scope = (owner: shown.status.ownerId, email: shown.email);
    if (_providers.read(_locallyDismissed(scope)).contains(row.changeId)) {
      return;
    }
    if (dismiss) {
      _providers.read(_locallyDismissed(scope).notifier).hide(row.changeId);
      widget.onDismiss(row);
    } else if (shown.busy != '*' && shown.busy != row.changeId) {
      widget.onApprove(row);
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) {
        final inputs = _inputs;
        return _build(context, inputs, ref.watch(_approvalListFrame(inputs)));
      },
    ),
  );

  Widget _build(
    BuildContext context,
    _ApprovalListInputs shown,
    _ApprovalListFrame view,
  ) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          'Approval requests',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 12),
        if (view.rows.isEmpty)
          const Text('Nothing is waiting for approval.')
        else
          for (final r in view.rows)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: ApprovalCard(
                row: r,
                accountEmail: shown.email,
                nowMs: view.now,
                busy: view.busy == '*' || view.busy == r.changeId,
                onApprove: () => _choose(shown, r, dismiss: false),
                onDismiss: () => _choose(shown, r, dismiss: true),
              ),
            ),
      ],
    );
  }
}

class ApprovalCard extends StatelessWidget {
  const ApprovalCard({
    super.key,
    required this.row,
    required this.accountEmail,
    required this.nowMs,
    required this.onApprove,
    required this.onDismiss,
    this.busy = false,
  });
  final ApprovalRow row;
  final String accountEmail;
  final int nowMs;
  final bool busy;
  final VoidCallback onApprove, onDismiss;

  @override
  Widget build(BuildContext context) {
    final fp = row.target == null ? null : fingerprintOf(row.target!);
    final text = approvalPrompt(
      kind: row.kind,
      accountEmail: accountEmail,
      requesterLabel: row.requesterLabel,
      requesterKind: row.requesterKind,
      requestedAtMs: row.requestedAt,
      nowMs: nowMs,
      fingerprint: fp,
    );
    final title = row.kind == 'passkey-add' ? 'Add a passkey' : 'Add a phone';
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: context.pal.card,
        border: Border.all(color: context.pal.line),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w700,
              color: context.pal.ink,
            ),
          ),
          const SizedBox(height: 8),
          if (text == null)
            Text(
              'This request could not be shown safely, so it cannot be approved here.',
              style: TextStyle(color: context.pal.muted),
            )
          else
            Text(text, style: TextStyle(color: context.pal.ink, height: 1.4)),
          if (fp != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
              decoration: BoxDecoration(
                color: context.pal.field,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                fp,
                key: const ValueKey('fingerprint'),
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.2,
                  color: context.pal.ink,
                ),
              ),
            ),
          ],
          const SizedBox(height: 10),
          Text(
            'Dismiss only hides this here. The request stays open until it expires.',
            style: TextStyle(color: context.pal.muted, fontSize: 12),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: FilledButton(
                  onPressed: text == null || busy ? null : onApprove,
                  style: FilledButton.styleFrom(
                    backgroundColor: context.pal.brand,
                  ),
                  child: Text(busy ? 'Waiting for unlock' : 'Approve'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton(
                  onPressed: busy ? null : onDismiss,
                  child: const Text('Dismiss'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
