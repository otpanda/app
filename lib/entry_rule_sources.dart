import 'otp_notice.dart';

import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'account_security/modal_draft.dart';
import 'browser_session_contract.dart';
import 'codes/rule_sources_presentation.dart';
import 'rule_action_dialog.dart';

/// Owner-only persistent rules, fetched afresh for this Details route.
class EntryRuleSources extends StatefulWidget {
  const EntryRuleSources({
    super.key,
    required this.bridge,
    required this.entryId,
    this.managementOnly = false,
    this.onHasContent,
  });
  final RuleBridge bridge;
  final String entryId;

  /// Existing rules can be read and deleted, but create/edit/resume are not
  /// ready: only Delete is offered.
  final bool managementOnly;

  /// Reports whether this widget shows anything (rules or an error) so the
  /// parent can drop an otherwise empty Sources row.
  final ValueChanged<bool>? onHasContent;
  @override
  State<EntryRuleSources> createState() => _EntryRuleSourcesState();
}

class _EntryRuleSourcesState extends State<EntryRuleSources> {
  final _providers = ProviderContainer();
  RuleSourcesPresentation get _presentation =>
      _providers.read(ruleSourcesPresentation.notifier);
  RuleSourcesView get _view => _providers.read(ruleSourcesPresentation);
  Object _scope = Object();
  int _read = 0;

  @override
  void initState() {
    super.initState();
    // Management-only rows stay offstage until a read finds content. Observe
    // outside the offstage Consumer so that read can reveal the whole row.
    _providers.listen(
      ruleSourcesPresentation,
      (_, next) => report(next),
      fireImmediately: true,
    );
    load();
  }

  @override
  void didUpdateWidget(covariant EntryRuleSources oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.bridge, widget.bridge) ||
        oldWidget.entryId != widget.entryId) {
      _scope = Object();
      reported = null;
      _presentation.reset();
      report(_view);
      load();
    } else if (oldWidget.onHasContent == null && widget.onHasContent != null) {
      reported = null;
      report(_view);
    }
  }

  @override
  void dispose() {
    _providers.dispose();
    super.dispose();
  }

  bool _current(Object scope) => mounted && identical(_scope, scope);

  Future<void> load() async {
    final scope = _scope;
    final read = ++_read;
    final entryId = widget.entryId;
    bool current() => _current(scope) && read == _read;
    try {
      final j = jsonDecode(await widget.bridge.readRules());
      if (!current()) return;
      if (j is! Map || j['rules'] is! List) throw const FormatException();
      final rows = <Map<String, dynamic>>[];
      for (final r in j['rules']) {
        if (r is! Map<String, dynamic> ||
            r['ruleId'] is! String ||
            r['entryId'] is! String ||
            r['sourceId'] is! String ||
            r['sender'] is! String ||
            !['active', 'paused', 'needs_reassign'].contains(r['status']) ||
            !['template', 'phrase', 'sender'].contains(r['basis'])) {
          throw const FormatException();
        }
        if (r['entryId'] == entryId) rows.add(r);
      }
      _presentation.loaded(rows, partial: j['next'] != null);
    } catch (_) {
      if (current()) _presentation.failed('Could not load matching rules.');
    }
  }

  Future<void> action(Map<String, dynamic> r, String op) async {
    final scope = _scope;
    final bridge = widget.bridge;
    final entryId = widget.entryId;
    bool canReview() =>
        _current(scope) &&
        !_view.busy &&
        (_view.rows?.any((row) => identical(row, r)) ?? false) &&
        (op == 'delete' || !widget.managementOnly);
    if (!canReview()) return;
    if (op == 'delete') {
      final yes = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Delete matching rule?'),
          content: Text(
            'Stop future matching from ${r['sender']}. Existing codes are not deleted.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Delete rule'),
            ),
          ],
        ),
      );
      if (yes != true || !canReview() || !_presentation.begin()) return;
      try {
        await bridge.deleteRule(r['ruleId']);
        if (_current(scope)) await load();
      } catch (_) {
        if (_current(scope)) {
          _presentation.failed(
            'Deletion outcome unconfirmed. Reload before trying again.',
          );
        }
      } finally {
        if (_current(scope)) _presentation.finish();
      }
      return;
    }
    String? phrase;
    if (op == 'edit') {
      final draft = modalDraft(r['phrase'] as String? ?? '');
      final value = await showDialog<String>(
        context: context,
        builder: (_) => ProviderScope(
          child: Consumer(
            builder: (c, ref, _) {
              ref.watch(draft);
              return AlertDialog(
                title: const Text('Change matching basis'),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Set a phrase, or leave blank to restore the saved template. A phrase can match other message templates.',
                    ),
                    TextFormField(
                      initialValue: ref.read(draft),
                      onChanged: ref.read(draft.notifier).update,
                      maxLength: 120,
                      decoration: const InputDecoration(
                        labelText: 'Matching phrase',
                      ),
                    ),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(c),
                    child: const Text('Cancel'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(c, ref.read(draft).trim()),
                    child: const Text('Review change'),
                  ),
                ],
              );
            },
          ),
        ),
      );
      if (value == null || !canReview()) return;
      phrase = value.isEmpty ? null : value.toLowerCase();
    }
    if (!mounted || !canReview()) return;
    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => RuleActionDialog(
        bridge: bridge,
        target: {
          'operation': op,
          'entryId': entryId,
          'ruleId': r['ruleId'],
          if (op == 'edit') 'phrase': phrase,
        },
      ),
    );
    if (_current(scope)) await load();
  }

  bool? reported;
  void report(RuleSourcesView view) {
    final has = (view.rows?.isNotEmpty ?? false) || view.error.isNotEmpty;
    if (reported == has || widget.onHasContent == null) return;
    reported = has;
    final scope = _scope;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_current(scope) && reported == has) widget.onHasContent?.call(has);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _body(context, ref.watch(ruleSourcesPresentation)),
    ),
  );

  Widget _body(BuildContext context, RuleSourcesView view) {
    final (rows: rules, :error, :busy) = view;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (rules == null && error.isEmpty && !widget.managementOnly)
          const Text('Loading matching rules...'),
        if (rules?.isEmpty == true && !widget.managementOnly)
          const Text('No saved email or SMS rules.'),
        for (final r in rules ?? <Map<String, dynamic>>[])
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${r['sourceLabel'] ?? r['kind']} · ${r['sender']}'),
                Text(
                  '${r['status'] == 'paused'
                      ? 'Paused'
                      : r['status'] == 'needs_reassign'
                      ? 'Needs reassignment'
                      : 'Active'} · ${r['basis'] == 'phrase'
                      ? 'phrase "${r['phrase']}"'
                      : r['basis'] == 'template'
                      ? 'message template'
                      : 'legacy sender rule'}',
                ),
                Wrap(
                  spacing: 6,
                  children: [
                    if (!widget.managementOnly && r['status'] == 'paused')
                      TextButton(
                        onPressed: busy ? null : () => action(r, 'resume'),
                        child: const Text('Resume'),
                      ),
                    if (!widget.managementOnly && r['status'] == 'active')
                      TextButton(
                        onPressed: busy ? null : () => action(r, 'edit'),
                        child: const Text('Change match'),
                      ),
                    TextButton(
                      onPressed: busy ? null : () => action(r, 'delete'),
                      child: const Text('Delete rule'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        if (error.isNotEmpty)
          OtpNotice(message: error, dismiss: OtpNoticeDismiss.manual),
        if (error.isNotEmpty)
          TextButton(
            onPressed: busy ? null : load,
            child: const Text('Reload rules'),
          ),
      ],
    );
  }
}
