import 'entry_rule_sources.dart';
import 'rules_capability.dart';

import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'codes/account_editor_presentation.dart';
import 'codes/workspace_presentation.dart';

import 'app_theme.dart';
import 'otp_notice.dart';

import 'browser_session_contract.dart';
import 'session_contract.dart';
import 'organization_contract.dart';

/// Routed account details. Only server-supplied metadata is shown.
class AccountDetailsPage extends StatefulWidget {
  final EntryManagementBridge? bridge;
  final VoidCallback onClose;
  final bool Function() isCurrent;
  final VoidCallback? onTags;
  final List<String> tags;
  final ManagedEntry entry;
  final OrganizationStore? organization;
  final Future<void> Function(OrganizationStore)? editTags;
  final Future<bool> Function(OrganizationStore source)? onOrganizationSaved;

  /// Called as soon as the server confirms the new label or account name, so
  /// the list can show it without waiting for a reload. Not called when the
  /// outcome is unknown.
  final void Function({String? service, String? account})? onConfirmed;
  const AccountDetailsPage({
    super.key,
    required this.bridge,
    required this.entry,
    required this.onClose,
    required this.isCurrent,
    this.onTags,
    this.organization,
    this.editTags,
    this.onOrganizationSaved,
    this.tags = const [],
    this.onConfirmed,
  });
  @override
  State<AccountDetailsPage> createState() => _AccountDetailsPageState();
}

class _AccountDetailsPageState extends State<AccountDetailsPage> {
  late final name = TextEditingController(text: widget.entry.service);
  late final account = TextEditingController(text: widget.entry.account);
  final _providers = ProviderContainer();
  AccountEditor get _editor => _providers.read(accountEditor.notifier);
  AccountEditorView get _view => _providers.read(accountEditor);
  bool get _current => mounted && widget.isCurrent();
  OrganizationStore? draft;
  OrganizationStore? openingOrganizationSource;
  Map<String, dynamic>? openingOrganization;
  void beginEdit() {
    if (!_current || _view.editing || _view.busy || _view.uncertain) return;
    final org = openingOrganizationSource = widget.organization;
    final document = openingOrganization = org?.document();
    draft = null;
    if (org != null && document != null) {
      draft = OrganizationStore()
        ..restore({
          'revision': org.revision,
          ...document,
          'ranking': <Object>[],
        }, (document['entries'] as List).map((e) => e['entryId'] as String));
    }
    final entry = widget.entry;
    name.text = entry.service;
    account.text = entry.account;
    _editor.edit(entry.service, entry.account);
  }

  bool get organizationDirty =>
      draft != null &&
      openingOrganization != null &&
      jsonEncode(openingOrganization) != jsonEncode(draft!.document());
  @override
  void dispose() {
    name.dispose();
    account.dispose();
    _providers.dispose();
    super.dispose();
  }

  bool dirty(AccountEditorView view) =>
      organizationDirty ||
      view.titleDraft.trim() != widget.entry.service ||
      view.loginDraft.trim() != widget.entry.account;

  Future<void> run(Future<void> Function() action, {bool close = false}) async {
    if (!_current || !_editor.beginOperation()) return;
    try {
      await action();
      if (close && _current) widget.onClose();
    } catch (_) {
      // The server may or may not have applied it: reload before retrying.
      if (_current) {
        _editor.showError(
          'Could not confirm the change. Check the list, then try again.',
          uncertain: true,
        );
      }
    } finally {
      if (mounted) _editor.finishOperation();
    }
  }

  Future<void> save() async {
    final view = _view;
    if (!_current ||
        view.titleDraft.trim().isEmpty ||
        !dirty(view) ||
        !_editor.beginOperation()) {
      return;
    }
    final confirmed = <String>[];
    final source = openingOrganizationSource;
    final before = openingOrganization;
    // An identical document from a different store is not the same editing
    // source. A staged device draft must never become an authenticated save.
    bool conflict() =>
        organizationDirty &&
        (source == null ||
            !identical(source, widget.organization) ||
            jsonEncode(source.document()) != jsonEncode(before));
    void tagConflict() {
      final prior = confirmed.isEmpty
          ? ''
          : '${confirmed.join(' and ')} saved. ';
      final what = identical(source, widget.organization)
          ? 'Tags changed elsewhere.'
          : 'The tags view was refreshed.';
      _editor.showError('$prior$what Cancel and reopen Edit to retry tags.');
    }

    try {
      if (conflict()) {
        tagConflict();
        return;
      }
      final label = view.titleDraft.trim();
      if (label != widget.entry.service) {
        await widget.bridge!.renameEntry(widget.entry.id, label);
        if (!_current) return;
        confirmed.add('Title');
        widget.onConfirmed?.call(service: label);
      }
      final acc = view.loginDraft.trim();
      if (acc != widget.entry.account) {
        await widget.bridge!.updateAccount(
          widget.entry.id,
          acc.isEmpty ? null : acc,
        );
        if (!_current) return;
        confirmed.add('Login');
        widget.onConfirmed?.call(account: acc);
      }
      if (organizationDirty && _current) {
        if (source == null ||
            before == null ||
            conflict() ||
            !source.applyDraft(before, draft!.document())) {
          tagConflict();
          return;
        }
        final undoTags = source.rollbackIfUnchanged(before);
        void tagSaveFailed({bool uncertain = false}) {
          final undone = undoTags();
          final prior = confirmed.isEmpty
              ? ''
              : '${confirmed.join(' and ')} saved. ';
          final local = undone
              ? 'The local tag change was undone.'
              : 'Newer tags were kept.';
          _editor.showError(
            '${prior}Could not confirm tags. $local Cancel and reopen Edit to check your tags.',
            uncertain: uncertain,
          );
        }

        bool saved;
        try {
          saved = await widget.onOrganizationSaved?.call(source) ?? false;
        } catch (_) {
          if (!_current) return;
          tagSaveFailed(uncertain: true);
          return;
        }
        if (!_current) return;
        if (!saved) {
          tagSaveFailed();
          return;
        }
      }
      if (_current) widget.onClose();
    } catch (_) {
      if (_current) {
        _editor.showError(
          '${confirmed.isEmpty ? '' : '${confirmed.join(' and ')} saved. '}Could not confirm the remaining change. Check the list before trying again.',
          uncertain: true,
        );
      }
    } finally {
      if (mounted) _editor.finishOperation();
    }
  }

  Future<void> remove() async {
    final view = _view;
    if (!_current || !view.editing || view.busy || view.uncertain) {
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        constraints: const BoxConstraints(maxWidth: 400),
        key: const Key('entry-delete-confirm'),
        title: const Text('Delete this account?'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: Text(
            '${widget.entry.service} and its codes will be removed from your account. This cannot be undone.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            key: const Key('entry-delete-yes'),
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.delete_outline),
            label: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true || !_current) return;
    final Object? b = widget.bridge;
    if (b is! EntryDeleteBridge) return;
    await run(() => b.deleteEntry(widget.entry.id), close: true);
  }

  void cancelEdit() {
    if (_view.busy) return;
    FocusScope.of(context).unfocus();
    name.text = widget.entry.service;
    account.text = widget.entry.account;
    draft = null;
    openingOrganizationSource = null;
    openingOrganization = null;
    _editor.cancel();
  }

  /// Authenticator chip for TOTP entries; saved matching rules (any entry kind)
  /// when the server says rules are available or manageable. Delete only when
  /// creation is not ready.
  Widget sourcesRow(
    BuildContext context,
    RulesCapability? cap,
    bool hasContent,
  ) {
    final showRules = cap?.showsRules == true;
    if (!widget.entry.totp && !showRules) return const SizedBox.shrink();
    final mgmtOnly = cap?.available != true;
    // Management-only with nothing to manage: no empty Sources row, except the
    // Authenticator chip for TOTP entries.
    final hide = showRules && mgmtOnly && !widget.entry.totp && !hasContent;
    return Visibility(
      visible: !hide,
      maintainState: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Divider(height: 1, color: context.pal.line),
          info(
            'Sources',
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (widget.entry.totp)
                  const Chip(
                    avatar: Icon(Icons.shield_outlined, size: 16),
                    label: Text('Authenticator codes'),
                  ),
                if (showRules)
                  EntryRuleSources(
                    bridge: widget.bridge as RuleBridge,
                    entryId: widget.entry.id,
                    managementOnly: mgmtOnly,
                    onHasContent: (v) {
                      if (mounted) _editor.rulesChanged(v);
                    },
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget info(String label, Widget value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: context.pal.muted,
          ),
        ),
        const SizedBox(height: 8),
        value,
      ],
    ),
  );
  Widget tagChips(AccountEditorView view, OrganizationView? staged) {
    final entryId = widget.entry.id;
    final input = draft;
    final tagged = staged?.preferencesFor(entryId)?.tagIds ?? const <String>{};
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        if (view.editing && input != null && staged != null) ...[
          for (final tag in staged.tags.where((tag) => tagged.contains(tag.id)))
            InputChip(
              avatar: const Icon(Icons.sell_outlined, size: 14),
              label: Text(tag.label),
              onDeleted: view.busy || view.uncertain
                  ? null
                  : () {
                      if (!_current || !identical(input, draft)) return;
                      input.setTags(
                        entryId,
                        input
                            .preferencesFor(entryId)
                            .tagIds
                            .where((id) => id != tag.id),
                      );
                    },
              deleteButtonTooltipMessage: 'Remove ${tag.label}',
            ),
        ] else ...[
          for (final tag in widget.tags)
            Chip(
              avatar: const Icon(Icons.sell_outlined, size: 14),
              label: Text(tag),
            ),
        ],
        if (view.editing && input != null && widget.editTags != null)
          ActionChip(
            key: const Key('entry-tags'),
            avatar: const Icon(Icons.add, size: 16),
            label: const Text('Add tags'),
            onPressed: view.busy || view.uncertain
                ? null
                : () async {
                    if (_current && identical(input, draft)) {
                      await widget.editTags!(input);
                    }
                  },
          ),
        if (widget.tags.isEmpty && !view.editing)
          Text('No tags', style: TextStyle(color: context.pal.muted)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) => _buildEditor(
        context,
        ref.watch(accountEditor),
        ref.watch(codesOrganization(draft)),
      ),
    ),
  );

  Widget _buildEditor(
    BuildContext context,
    AccountEditorView view,
    OrganizationView? staged,
  ) {
    final (
      :editing,
      :busy,
      :uncertain,
      :error,
      :hasRuleContent,
      :titleDraft,
      loginDraft: _,
    ) = view;
    return Scaffold(
      key: const Key('account-details'),
      appBar: AppBar(
        leading: IconButton(
          tooltip: 'Back to codes',
          onPressed: busy
              ? null
              : () {
                  if (editing) {
                    cancelEdit();
                  } else {
                    widget.onClose();
                  }
                },
          icon: const Icon(Icons.arrow_back),
        ),
        title: Text(editing ? 'Edit account' : 'Account details'),
        actions: [
          if (!editing && widget.bridge != null)
            IconButton(
              key: const Key('entry-edit'),
              tooltip: 'Edit account',
              onPressed: uncertain ? null : beginEdit,
              icon: const Icon(Icons.edit_outlined),
            ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            Expanded(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: Row(
                          children: [
                            CircleAvatar(
                              backgroundColor: context.pal.field,
                              child: Text(
                                widget.entry.service.isEmpty
                                    ? '?'
                                    : widget.entry.service
                                          .substring(0, 1)
                                          .toUpperCase(),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    widget.entry.service,
                                    style: const TextStyle(
                                      fontSize: 18,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  if (widget.entry.account.isNotEmpty)
                                    Text(
                                      widget.entry.account,
                                      style: TextStyle(
                                        color: context.pal.muted,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      info(
                        'Title',
                        editing
                            ? TextField(
                                key: const Key('entry-name'),
                                controller: name,
                                enabled: !busy && !uncertain,
                                maxLength: 120,
                                onChanged: _editor.titleChanged,
                                decoration: const InputDecoration(
                                  isDense: true,
                                  counterText: '',
                                  border: OutlineInputBorder(),
                                  contentPadding: EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 13,
                                  ),
                                ),
                              )
                            : Text(
                                widget.entry.service,
                                key: const Key('entry-title-value'),
                              ),
                      ),
                      Divider(height: 1, color: context.pal.line),
                      info(
                        'Login',
                        editing
                            ? TextField(
                                key: const Key('entry-account'),
                                controller: account,
                                enabled: !busy && !uncertain,
                                maxLength: 120,
                                onChanged: _editor.loginChanged,
                                decoration: const InputDecoration(
                                  isDense: true,
                                  counterText: '',
                                  border: OutlineInputBorder(),
                                  contentPadding: EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 13,
                                  ),
                                ),
                              )
                            : Text(
                                widget.entry.account.isEmpty
                                    ? 'Not set'
                                    : widget.entry.account,
                              ),
                      ),
                      if (widget.bridge is RuleBridge)
                        RulesCapable(
                          bridge: widget.bridge as RuleBridge,
                          builder: (context, cap) =>
                              sourcesRow(context, cap, hasRuleContent),
                        )
                      else
                        sourcesRow(context, null, hasRuleContent),
                      if (widget.entry.issuer != null) ...[
                        Divider(height: 1, color: context.pal.line),
                        info('Issuer', Text(widget.entry.issuer!)),
                      ],
                      Divider(height: 1, color: context.pal.line),
                      info('Tags', tagChips(view, staged)),
                      if (widget.entry.createdAt != null) ...[
                        Divider(height: 1, color: context.pal.line),
                        info(
                          'Added',
                          Text(() {
                            final d = DateTime.fromMillisecondsSinceEpoch(
                              widget.entry.createdAt!,
                            ).toLocal();
                            return '${d.day}/${d.month}/${d.year}';
                          }()),
                        ),
                      ],
                      if (error.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          child: OtpNotice(
                            key: const Key('entry-error'),
                            message: error,
                            // Keep the explanation visible while this editor
                            // refuses to save an unconfirmed change again.
                            dismiss: uncertain
                                ? OtpNoticeDismiss.persistent
                                : OtpNoticeDismiss.manual,
                            onDismiss: _editor.dismissError,
                          ),
                        ),
                      if (editing && widget.bridge is EntryDeleteBridge)
                        Padding(
                          padding: const EdgeInsets.only(top: 24),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              key: const Key('entry-delete'),
                              onPressed: busy || uncertain ? null : remove,
                              icon: Icon(
                                Icons.delete_outline,
                                color: context.pal.danger,
                              ),
                              label: Text(
                                'Delete account',
                                style: TextStyle(color: context.pal.danger),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            if (editing)
              Container(
                key: const Key('entry-edit-bar'),
                decoration: BoxDecoration(
                  color: context.pal.card,
                  border: Border(top: BorderSide(color: context.pal.line)),
                ),
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
                child: IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          key: const Key('entry-cancel'),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size.fromHeight(48),
                          ),
                          onPressed: busy ? null : cancelEdit,
                          child: const Text('Cancel'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: FilledButton(
                          key: const Key('entry-save'),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size.fromHeight(48),
                          ),
                          onPressed:
                              busy ||
                                  uncertain ||
                                  !dirty(view) ||
                                  titleDraft.trim().isEmpty
                              ? null
                              : save,
                          child: busy
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Text('Save'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
