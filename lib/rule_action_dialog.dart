import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'browser_session_contract.dart';
import 'codes/review_dialog_presentation.dart';
import 'rule_action_contract.dart';

/// Call only from an explicitly enabled real-account surface, never fixtures.
class RuleActionDialog extends StatefulWidget {
  final RuleBridge bridge;
  final Map<String, dynamic> target;
  const RuleActionDialog({
    super.key,
    required this.bridge,
    required this.target,
  });
  @override
  State<RuleActionDialog> createState() => _RuleActionDialogState();
}

class _RuleActionDialogState extends State<RuleActionDialog> {
  final _providers = ProviderContainer();
  late final Map<String, dynamic> _target;
  ReviewDialogPresentation get _presentation =>
      _providers.read(reviewDialogState.notifier);
  ReviewDialogView get _view => _providers.read(reviewDialogState);
  bool _retired = false;
  bool get _current => mounted && !_retired;
  int checks = 0;
  Timer? timer;

  @override
  void dispose() {
    timer?.cancel();
    _providers.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant RuleActionDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.bridge, oldWidget.bridge) ||
        !mapEquals(_target, widget.target)) {
      _retired = true;
      timer?.cancel();
      _presentation.retire();
    }
  }

  /// Status only, never a new begin. Bounded: 2s, 4s, 8s, 16s, then the user
  /// decides.
  void backoff() {
    if (!_current || _view.phase != 'pending' || checks >= 4) return;
    timer?.cancel();
    timer = Timer(Duration(seconds: 2 << checks), () {
      checks++;
      if (_current && !_view.busy && _view.phase == 'pending') {
        check(auto: true);
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _target = Map.unmodifiable(widget.target);
    final current = widget.bridge.ruleState;
    if (reviewOutcomeUnconfirmed(current)) {
      _presentation.resume(current);
    } else {
      prepare();
    }
  }

  Future<void> prepare() async {
    try {
      final text = await widget.bridge.rulePrepare(jsonEncode(_target));
      if (text.length > 8192) throw const FormatException();
      final value = jsonDecode(text);
      if (value is! Map<String, dynamic> ||
          value['entryId'] != _target['entryId'] ||
          value['irreversible'] != false ||
          value['label'] is! String ||
          value['futureRecipients'] is! int ||
          value['futureAutomations'] is! int) {
        throw const FormatException();
      }
      if (_current) _presentation.prepared(value);
    } catch (_) {
      if (_current) _presentation.resume('unavailable');
    }
  }

  Future<void> confirm() async {
    if (!_current || !_presentation.beginConfirmation()) return;
    String result;
    try {
      result = await widget.bridge.ruleConfirm();
    } catch (_) {
      result = 'unknown';
    }
    if (_current) {
      _presentation.resume(result);
      backoff();
    }
  }

  Future<void> check({bool auto = false}) async {
    if (!_current || !_presentation.beginStatusCheck()) return;
    if (!auto) checks = 0;
    String result;
    try {
      result = await widget.bridge.ruleReconcile();
    } catch (_) {
      result = 'unknown';
    }
    if (_current) {
      _presentation.resume(result);
      backoff();
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _buildDialog(context, ref.watch(reviewDialogState)),
    ),
  );

  Widget _buildDialog(BuildContext context, ReviewDialogView view) {
    final (phase: state, summary: s, :proof, :busy) = view;
    final uncertain = reviewOutcomeUnconfirmed(state);
    return PopScope(
      canPop: false,
      child: AlertDialog(
        constraints: const BoxConstraints(maxWidth: 520),
        title: const Text('Confirm matching rule'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (s != null) ...[
                Text(
                  s['label'] as String,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                if (s['accountName'] is String &&
                    (s['accountName'] as String).isNotEmpty)
                  Text(s['accountName'] as String),
                Text(ruleDisclosure(s)),
              ],
              const SizedBox(height: 12),
              if (busy) const CircularProgressIndicator(),
              Text(switch (state) {
                'loading' => 'Checking the selected entry…',
                'confirm' =>
                  proof
                      ? 'Check the account and recipients before confirming with your passkey.'
                      : 'This entry is not shared with anyone. Check it before confirming.',
                'authenticating' =>
                  proof
                      ? 'Complete the passkey prompt. Do not submit again.'
                      : 'Saving the rule. Do not submit again.',
                'applied' => 'Rule confirmed for future matching codes.',
                'applied-unavailable' => 'Rule change was applied. Its details could not be loaded right now. Reopen the account Details to see the current rule.',
                'not-applied' => 'Server confirmed the rule was not changed.',
                'pending' =>
                  'Rule confirmation is pending. No new request has been sent.',
                'unknown' => 'Could not confirm the outcome. It may have happened. Check status or sign in again and review the entry before trying another rule change.',
                'cancelled' =>
                  'Confirmation cancelled. No rule change was sent.',
                'expired' => 'Confirmation expired. Close and start again.',
                'paused' => 'An identical rule is paused. It has not been resumed. Close and choose Resume for that rule.',
                'idle' => 'Session changed. Sign in and review the entry. A request already sent may still have completed.',
                _ => 'This action can\'t be completed here right now. No confirmation was requested. Check your connection and try again.',
              }),
            ],
          ),
        ),
        actions: [
          if (state == 'confirm')
            FilledButton(
              onPressed: canConfirmReview(view) ? confirm : null,
              child: Text(proof ? 'Confirm with passkey' : 'Confirm'),
            ),
          if (uncertain)
            OutlinedButton(
              onPressed: busy ? null : check,
              child: const Text('Check status'),
            ),
          if (uncertain)
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(context, false),
              child: const Text('Close, keep outcome unconfirmed'),
            ),
          if (!uncertain)
            TextButton(
              onPressed: busy
                  ? null
                  : () {
                      if (_current) {
                        try {
                          widget.bridge.ruleDismiss();
                        } catch (_) {}
                      }
                      Navigator.pop(
                        context,
                        state == 'applied' || state == 'applied-unavailable',
                      );
                    },
              child: Text(
                state == 'applied' || state == 'applied-unavailable'
                    ? 'Done'
                    : 'Close',
              ),
            ),
        ],
      ),
    );
  }
}
