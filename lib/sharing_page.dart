import 'adaptive_panel.dart';
import 'otp_notice.dart';

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';
import 'package:material_ui/material_ui.dart';

import 'app_theme.dart';
import 'management_contract.dart';
import 'transfer/qr_view.dart';
import 'profile_header.dart';
import 'sensitive_clipboard.dart';
import 'session_contract.dart';
import 'native/native_contacts.dart';
import 'sharing_contract.dart';
import 'sharing_dialog_presentation.dart';
import 'sharing_page_presentation.dart';
import 'settings_hub.dart' show settingsCard;

/// Static Settings content when the session cannot reach sharing services.
/// It holds no account data and never mounts the live sharing client.
class SharingSettingsOffline extends StatelessWidget {
  const SharingSettingsOffline({super.key});

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(16),
    children: [
      settingsCard('Share with people', [
        FilledButton.icon(
          onPressed: null,
          icon: const Icon(Icons.link),
          label: const Text('Invite someone with a link'),
        ),
        const SizedBox(height: 8),
        FilledButton.tonalIcon(
          onPressed: null,
          icon: const Icon(Icons.alternate_email),
          label: const Text('Share with an email address'),
        ),
      ]),
      settingsCard('Machine access', [
        OutlinedButton.icon(
          onPressed: null,
          icon: const Icon(Icons.memory),
          label: const Text('New machine profile'),
        ),
      ]),
    ],
  );
}

/// Sharing and machine-access page, mounted only by an explicit sharing client.
/// Runtime identity and owner checks protect each action.
///
/// - Share with a person: owner-made invite link, accepted while signed in.
/// - Remembered recipients: people who already accepted a share. Shown to the
///   owner only, with name, picture and email. Share again needs no new link.
/// - Machine access: profiles with all / selected / all-except-selected
///   accounts, and tokens with a one-year default or never expires.
///
/// Machine profiles and token metadata are loaded from the API, so they
/// survive a reload. A token secret is shown once at creation and never again.
/// A profile may name entries the viewer owns and entries delegated to them
/// with machine permission. Machine code reads stay one account and one code
/// per source; that is enforced by the API and is not configured here.
class SharingPage extends StatefulWidget {
  final SharingClient client;
  final Set<String>? initialEntryIds;

  /// Entries the viewer owns. Only these can be named in a share.
  final List<ManagedEntry> entries;
  final Future<void> Function(String text) copy;
  final Future<void> Function(String text) share;
  final DateTime Function() now;

  /// Android system-contact email suggestions for the typed-email share.
  /// Unavailable (web, desktop) means manual entry only.
  final ContactEmailSource contacts;
  const SharingPage({
    super.key,
    required this.client,
    this.initialEntryIds,
    required this.entries,
    this.copy = copySensitive,
    this.share = _platformShare,
    this.now = DateTime.now,
    this.contacts = const UnavailableContactEmails(),
  });
  @override
  State<SharingPage> createState() => _SharingPageState();
}

Future<void> _platformShare(String text) async {
  // Linux uses an email composer, not a share sheet. Keep the promised copy
  // fallback instead. An unavailable result elsewhere means unreported outcome,
  // not unsupported sharing, and dismissal must never trigger a clipboard write.
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
    throw UnsupportedError('No platform share sheet');
  }
  await SharePlus.instance.share(
    ShareParams(
      text: text,
      mailToFallbackEnabled: false,
      downloadFallbackEnabled: false,
    ),
  );
}

/// Key for a sharing panel. It must compare equal across rebuilds: the codes
/// page rebuilds every second, and a key that changes each time recreates the
/// panel and refetches people and machine access in a loop. A record holding a
/// List never compares equal (lists compare by identity), so the selected ids
/// are joined into one string.
Key sharingPanelKey(Object? identity, Iterable<String> ids) =>
    ValueKey((identity, (ids.toList()..sort()).join(',')));

class _Terms {
  final AccessMode mode;
  final List<String> entryIds;
  final bool canDelegate;
  final String? name;
  const _Terms(this.mode, this.entryIds, this.canDelegate, [this.name]);
}

String modeLabel(AccessMode m) => switch (m) {
  AccessMode.all => 'All accounts, including future accounts',
  AccessMode.allow => 'Only selected accounts',
  AccessMode.deny => 'Legacy exclusions (unchanged until you save new access)',
};

String invitationTime(int milliseconds) {
  final d = DateTime.fromMillisecondsSinceEpoch(milliseconds).toLocal();
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  final time =
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}:${d.second.toString().padLeft(2, '0')}';
  return '${d.day} ${months[d.month - 1]} ${d.year}, $time';
}

String grantSummary(ContactGrant g) =>
    '${modeLabel(g.mode)}${g.canDelegate ? ', can share with their machines' : ''}';

class _SharingPageState extends State<SharingPage> {
  final _providers = ProviderContainer();
  SharingPagePresentation get _view =>
      _providers.read(sharingPagePresentation.notifier);
  List<MachineEntry> get machineEntries =>
      _providers.read(sharingPagePresentation).machineEntries;

  @override
  void initState() {
    super.initState();
    unawaited(load());
    unawaited(loadMachine());
  }

  @override
  void dispose() {
    _providers.dispose();
    super.dispose();
  }

  Future<void> loadMachine() async {
    if (!mounted) return;
    const section = SharingRead.machines;
    final run = _view.startRead(section);
    final client = widget.client;
    try {
      final profiles = await client.listProfiles();
      if (!mounted || !_view.current(section, run)) return;
      final entries = await client.listMachineEntries();
      if (mounted) _view.machines(run, profiles, entries);
    } catch (e) {
      if (mounted) _view.fail(section, run, _loadFailure('machine access', e));
    }
  }

  Future<void> load() async {
    if (!mounted) return;
    const section = SharingRead.people;
    final run = _view.startRead(section);
    final client = widget.client;
    try {
      final list = await client.listContacts();
      if (!mounted || !_view.current(section, run)) return;
      final pending = await client.listInvites();
      if (mounted) _view.people(run, list, pending);
    } catch (e) {
      if (mounted) _view.fail(section, run, _loadFailure('people', e));
    }
  }

  String _loadFailure(String section, Object e) {
    if (e is ClientFailure && e.status == 401) {
      return 'Could not load $section. Sign in again, then refresh.';
    }
    if (e is ClientFailure && e.status == 404) {
      return 'Could not load $section. The server does not support this request yet. Try again after the server update.';
    }
    if (e is ClientFailure) {
      // Plain sentences, one per failing layer, so a report of the card text
      // pinpoints the cause without codes or internals on screen (#434).
      final s = e.status ?? 0;
      if (s == 503) {
        return 'Could not load $section. The app paused this request to keep your account safe. Close and reopen the app, then try again.';
      }
      if (s == 429) {
        return 'Could not load $section. Too many requests. Wait a minute and try again.';
      }
      if (s >= 500) {
        return 'Could not load $section. The server had a problem. Try again in a moment.';
      }
      return 'Could not load $section. The server did not accept the request. Update the app and try again.';
    }
    return 'Could not load $section. Check your connection and try again.';
  }

  String _failure(Object e) => e is MutationUnconfirmed
      ? e.toString()
      : e is ClientFailure && e.status == 401
      ? 'The request was rejected. Sign in again, then refresh before trying again.'
      : e is ClientFailure && e.status == 404
      ? 'The server does not support this request yet. No link was returned. Try again after the server update.'
      : e is ClientFailure && e.status == 429
      ? 'Too many changes. Try again in a minute.'
      : e is ClientFailure && e.status == 503
      ? 'Could not confirm the change. Refresh before trying again; it may already have happened.'
      : e is ArgumentError
      ? 'Check the choices and try again.'
      : 'That did not work. Check the choices and try again.';

  /// Runs one change. Never retries. Reloads people afterwards whatever happened.
  Future<T?> _run<T>(
    Future<T> Function() change, {
    String? failureTitle,
  }) async {
    if (!mounted || !_view.startChange()) return null;
    try {
      return await change();
    } catch (e) {
      if (mounted) {
        _view.say(_failure(e));
        if (failureTitle != null) {
          await showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              key: const Key('sharing-change-failure'),
              title: Text(failureTitle),
              content: Text(_failure(e)),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Close'),
                ),
              ],
            ),
          );
        }
      }
      return null;
    } finally {
      if (mounted) {
        _view.finishChange();
        await load();
        await loadMachine();
      }
    }
  }

  Future<_Terms?> _askTerms(
    String title,
    String confirm, {
    bool delegation = true,
    _Terms? initial,
  }) => showAdaptivePanel<_Terms>(
    context: context,
    builder: (_) => _TermsDialog(
      title: title,
      confirm: confirm,
      entries: widget.entries,
      delegation: delegation,
      initial:
          initial ??
          (widget.initialEntryIds == null
              ? _Terms(AccessMode.allow, const [], false)
              : _Terms(
                  AccessMode.allow,
                  widget.initialEntryIds!
                      .where((id) => widget.entries.any((e) => e.id == id))
                      .toList(),
                  false,
                )),
    ),
  );

  _Terms get _initialTerms => widget.initialEntryIds == null
      ? _Terms(AccessMode.allow, const [], false)
      : _Terms(
          AccessMode.allow,
          widget.initialEntryIds!
              .where((id) => widget.entries.any((e) => e.id == id))
              .toList(),
          false,
        );

  Future<void> _creation(
    Widget Function(void Function(Future<Widget> Function())) input, {
    String failureTitle = 'Could not finish',
  }) async {
    await showAdaptivePanel<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _CreationFlow(
        input: input,
        failure: _failure,
        failureTitle: failureTitle,
      ),
    );
    if (mounted) {
      await load();
      await loadMachine();
    }
  }

  Widget _tokenResult(MachineTokenCreated token, String label) => _SecretDialog(
    key: const Key('token-secret'),
    title: 'Token for $label',
    secret: token.token,
    note: 'Copy it now. It is shown once. A machine using it can read one code per source for one account at a time. Revoke the profile to cut it off.',
    copy: widget.copy,
    share: widget.share,
    valueLabel: 'token',
  );

  Future<void> invite() => _creation(
    (submit) => _TermsDialog(
      title: 'Invite someone',
      confirm: 'Create link',
      entries: widget.entries,
      delegation: true,
      initial: _initialTerms,
      onSubmit: (terms) => submit(() async {
        final created = await widget.client.createInvite(
          mode: terms.mode,
          entryIds: terms.entryIds,
          canDelegate: terms.canDelegate,
          ttlSeconds: const Duration(days: 3).inSeconds,
        );
        return _SecretDialog(
          key: const Key('invite-link'),
          title: 'Invite link',
          secret: created.link().toString(),
          qr: created.link().toString(),
          note: 'Send this to one person. They open the link and sign in or create an account to accept. It works once and expires in 3 days. You will not see it again.',
          copy: widget.copy,
          share: widget.share,
        );
      }),
    ),
    failureTitle: 'Could not create invite link',
  );

  /// Typed-email share (user decision): one address, then the usual terms.
  /// The response is identical whether the share landed immediately or went
  /// out as an invite mail, so the confirmation says only what is known.
  Future<void> shareByEmail() async {
    final email = await showDialog<String>(
      context: context,
      builder: (_) => _EmailShareDialog(source: widget.contacts),
    );
    if (email == null || !mounted) return;
    final terms = await _askTerms('Share by email', 'Share');
    if (terms == null || !mounted) return;
    final done = await _run(
      () => widget.client
          .shareByEmail(
            email: email,
            mode: terms.mode,
            entryIds: terms.entryIds,
            canDelegate: terms.canDelegate,
          )
          .then((_) => true),
    );
    if (done != true || !mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => AlertDialog(
        key: const Key('share-email-sent'),
        title: const Text('Share requested'),
        content: Text(
          'If $email already has an OTPanda account, it can see the share '
          'now. Otherwise we will try to email a single-use invite, valid for 3 days. '
          'Email delivery is not guaranteed.',
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

  Future<void> shareAgain(SharingContact c) async {
    final terms = await _askTerms(
      c.grant == null ? 'Share again' : 'Change access',
      c.grant == null ? 'Share' : 'Save',
      initial: c.grant == null
          ? null
          : _Terms(c.grant!.mode, const [], c.grant!.canDelegate),
    );
    if (terms == null || !mounted) return;
    await _run(
      () => c.grant == null
          ? widget.client.createGrantForContact(
              contactRef: c.contactRef,
              mode: terms.mode,
              entryIds: terms.entryIds,
              canDelegate: terms.canDelegate,
            )
          : widget.client.updateGrant(
              contactRef: c.contactRef,
              mode: terms.mode,
              entryIds: terms.entryIds,
              canDelegate: terms.canDelegate,
            ),
    );
  }

  Future<void> revoke(SharingContact c) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('revoke-confirm'),
        title: const Text('Stop sharing?'),
        content: Text(
          '${_who(c)} loses access now, and so do their machine profiles.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('revoke-yes'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Stop sharing'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await _run(() => widget.client.revokeGrant(c.contactRef));
  }

  Future<void> hide(SharingContact c) =>
      _run(() => widget.client.removeContact(c.contactRef));

  String _who(SharingContact c) => c.name ?? c.email ?? 'This person';

  Future<void> newProfile() => _creation(
    (submit) => _TermsDialog(
      title: 'New machine profile',
      confirm: 'Create',
      entries: [
        for (final e in machineEntries)
          ManagedEntry(
            e.entryId,
            e.label,
            e.owned
                ? e.account
                : (e.account.isEmpty
                      ? 'Shared with you'
                      : '${e.account} · shared with you'),
            false,
          ),
      ],
      initial: widget.initialEntryIds?.isNotEmpty == true
          ? _Terms(
              AccessMode.allow,
              widget.initialEntryIds!
                  .where((id) => machineEntries.any((e) => e.entryId == id))
                  .toList(),
              false,
            )
          : null,
      delegation: false,
      askName: true,
      onSubmit: (terms) => submit(() async {
        final label = terms.name ?? '';
        final id = await widget.client.createProfile(
          name: label,
          mode: terms.mode,
          entryIds: terms.entryIds,
        );
        return _ExpiryDialog(
          onChoice: (choice) => submit(() async {
            final token = await (choice == Duration.zero
                ? widget.client.createMachineToken(id, neverExpires: true)
                : widget.client.createMachineToken(id, ttl: choice));
            return _tokenResult(token, label);
          }),
        );
      }),
    ),
  );

  Future<void> newToken(String profileId, String label) => _creation(
    (submit) => _ExpiryDialog(
      onChoice: (choice) => submit(() async {
        final token = await (choice == Duration.zero
            ? widget.client.createMachineToken(profileId, neverExpires: true)
            : widget.client.createMachineToken(profileId, ttl: choice));
        return _tokenResult(token, label);
      }),
    ),
  );

  Future<bool> _confirm(
    String title,
    String body,
    Key yes,
    String label,
  ) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: yes,
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(label),
            ),
          ],
        ),
      ) ==
      true;

  Future<void> revokeProfile(MachineProfileInfo p) async {
    if (!await _confirm(
      'Revoke ${p.name}?',
      'Every token of this profile stops working now.',
      const Key('profile-revoke-yes'),
      'Revoke profile',
    )) {
      return;
    }
    await _run(() => widget.client.revokeProfile(p.profileId));
  }

  Future<void> revokeToken(MachineProfileInfo p, MachineTokenInfo t) async {
    if (!await _confirm(
      'Revoke this token?',
      'Only this token stops working. The profile and its other tokens keep working.',
      const Key('token-revoke-yes'),
      'Revoke token',
    )) {
      return;
    }
    await _run(() => widget.client.revokeToken(p.profileId, t.tokenId));
  }

  String _date(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)}';
  }

  String _tokenLine(MachineTokenInfo t, bool active) {
    final status = t.revokedAt != null
        ? 'Revoked'
        : active
        ? 'Active'
        : 'Expired';
    final ends = t.expiresAt == null
        ? 'never expires'
        : 'expires ${_date(t.expiresAt!)}';
    return '$status, created ${_date(t.createdAt)}, $ends';
  }

  Widget _profile(
    BuildContext context,
    MachineProfileInfo p,
    bool busy,
    Map<MachineTokenInfo, bool> activity,
  ) {
    final tokens = p.tokens.where((t) => t.revokedAt == null).toList();
    return Card(
      key: Key('profile-${p.profileId}'),
      margin: const EdgeInsets.only(top: 10),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(p.name, style: const TextStyle(fontWeight: FontWeight.w600)),
            Text(
              '${modeLabel(p.mode)}'
              '${p.mode == AccessMode.all ? '' : ', ${p.entryIds.length} listed'}',
              style: TextStyle(fontSize: 12, color: context.pal.muted),
            ),
            if (p.revokedAt != null)
              Text(
                'Revoked',
                style: TextStyle(fontSize: 12, color: context.pal.muted),
              ),
            ExpansionTile(
              key: PageStorageKey('profile-tokens-${p.profileId}'),
              tilePadding: EdgeInsets.zero,
              childrenPadding: EdgeInsets.zero,
              title: Text(
                '${tokens.length} token${tokens.length == 1 ? '' : 's'}',
              ),
              children: [
                for (final t in tokens)
                  ListTile(
                    key: Key('token-${t.tokenId}'),
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      _tokenLine(t, activity[t] ?? false),
                      style: const TextStyle(fontSize: 12),
                    ),
                    trailing: p.revokedAt == null && t.revokedAt == null
                        ? TextButton.icon(
                            key: Key('token-revoke-${t.tokenId}'),
                            onPressed: busy ? null : () => revokeToken(p, t),
                            icon: const Icon(Icons.block, size: 18),
                            label: const Text('Revoke'),
                          )
                        : null,
                  ),
              ],
            ),
            if (p.revokedAt == null)
              Align(
                alignment: Alignment.centerRight,
                child: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      key: Key('new-token-${p.profileId}'),
                      onPressed: busy
                          ? null
                          : () => newToken(p.profileId, p.name),
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('New token'),
                    ),
                    OutlinedButton.icon(
                      key: Key('profile-revoke-${p.profileId}'),
                      onPressed: busy ? null : () => revokeProfile(p),
                      icon: const Icon(Icons.block, size: 18),
                      label: const Text('Revoke profile'),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) => _buildSharing(
        context,
        ref.watch(sharingPagePresentation),
        ref.watch(sharingTokenActivity(widget.now().millisecondsSinceEpoch)),
      ),
    ),
  );

  Widget _buildSharing(
    BuildContext context,
    SharingPageView view,
    Map<MachineTokenInfo, bool> activity,
  ) {
    final list = view.contacts;
    final invites = view.invites;
    final busy = view.busy;
    final loadError = view.loadError;
    final notice = view.notice;
    final machineProfiles = view.machineProfiles;
    final machineError = view.machineError;
    final selection = _initialTerms.entryIds;
    return ListView(
      key: const Key('sharing-page'),
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          'Share with people',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: context.pal.ink,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'People you share with can read codes. Only you can change accounts.',
          style: TextStyle(color: context.pal.muted),
        ),
        // The selection the page was opened with (from the selection
        // toolbar), so the active accounts are unambiguous.
        if (selection.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(
            selection.length == 1
                ? 'Sharing 1 selected account'
                : 'Sharing ${selection.length} selected accounts',
            key: const Key('sharing-selection-count'),
            style: TextStyle(
              fontWeight: FontWeight.w600,
              color: context.pal.ink,
            ),
          ),
        ],
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const Key('invite-button'),
          onPressed: busy ? null : invite,
          icon: const Icon(Icons.link),
          label: const Text('Invite someone with a link'),
        ),
        const SizedBox(height: 8),
        FilledButton.tonalIcon(
          key: const Key('share-email-button'),
          onPressed: busy ? null : shareByEmail,
          icon: const Icon(Icons.alternate_email),
          label: const Text('Share with an email address'),
        ),
        const SizedBox(height: 12),
        if (invites.isNotEmpty) ...[
          Text(
            'Pending invitations',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: context.pal.ink,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            'Links appear only once. Revoke an unused invitation before making a replacement if its link was lost.',
          ),
          for (final invite in invites)
            Card(
              key: Key('pending-invite-${invite.inviteId}'),
              margin: const EdgeInsets.only(top: 10),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        if (invite.byEmail != null) ...[
                          Tooltip(
                            message: invite.byEmail!
                                ? 'Email invitation'
                                : 'Link invitation',
                            child: Icon(
                              invite.byEmail!
                                  ? Icons.alternate_email
                                  : Icons.link,
                              key: Key('invite-kind-${invite.inviteId}'),
                              semanticLabel: invite.byEmail!
                                  ? 'Email invitation'
                                  : 'Link invitation',
                            ),
                          ),
                          const SizedBox(width: 12),
                        ],
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                modeLabel(invite.mode),
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              Text(
                                'Expires ${invitationTime(invite.expiresAt)}',
                              ),
                              Text(
                                'Created ${invitationTime(invite.createdAt)}',
                              ),
                              if (invite.canDelegate)
                                const Text('Machine sharing allowed'),
                            ],
                          ),
                        ),
                      ],
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        key: Key('revoke-invite-${invite.inviteId}'),
                        onPressed: busy
                            ? null
                            : () => _run(
                                () =>
                                    widget.client.revokeInvite(invite.inviteId),
                              ),
                        icon: const Icon(Icons.block, size: 18),
                        label: const Text('Revoke'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 12),
        ],
        if (loadError.isNotEmpty)
          Row(
            children: [
              Expanded(
                child: OtpNotice(
                  message: loadError,
                  key: const Key('load-error'),
                  dismiss: OtpNoticeDismiss.manual,
                ),
              ),
              TextButton(
                key: const Key('load-retry'),
                onPressed: load,
                child: const Text('Try again'),
              ),
            ],
          )
        else if (list == null)
          const Center(child: CircularProgressIndicator())
        else if (list.isEmpty)
          Text(
            'People you share with will appear here, so you do not need to '
            'send them another link.',
            key: const Key('no-contacts'),
            style: TextStyle(color: context.pal.muted),
          )
        else
          for (final c in list) _contact(context, c, busy),
        if (notice.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: OtpNotice(
              message: notice,
              key: const Key('sharing-notice'),
              dismiss: OtpNoticeDismiss.manual,
              onDismiss: () => _view.say(''),
            ),
          ),
        const SizedBox(height: 28),
        Text(
          'Machine access',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: context.pal.ink,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'A profile has tokens for scripts and devices. Each read returns one '
          'code per source for one account.',
          style: TextStyle(color: context.pal.muted),
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          key: const Key('profile-button'),
          onPressed: busy || machineProfiles == null ? null : newProfile,
          icon: const Icon(Icons.memory),
          label: const Text('New machine profile'),
        ),
        if (machineError.isNotEmpty)
          Row(
            children: [
              Expanded(
                child: OtpNotice(
                  message: machineError,
                  key: const Key('machine-error'),
                  dismiss: OtpNoticeDismiss.manual,
                ),
              ),
              TextButton(
                key: const Key('machine-retry'),
                onPressed: loadMachine,
                child: const Text('Try again'),
              ),
            ],
          )
        else if (machineProfiles == null)
          const Padding(
            padding: EdgeInsets.only(top: 12),
            child: Center(child: CircularProgressIndicator()),
          )
        else
          for (final p in machineProfiles) _profile(context, p, busy, activity),
      ],
    );
  }

  Widget _contact(BuildContext context, SharingContact c, bool busy) {
    final who = _who(c);
    return Card(
      key: Key('contact-${c.contactRef}'),
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                // Never ask a third-party avatar service about a contact's email.
                ProfileAvatar(
                  email: c.email ?? c.name ?? '?',
                  googlePicture: c.picture?.toString(),
                  size: 40,
                  allowGravatar: false,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        who,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      if (c.name != null && c.email != null)
                        Text(
                          c.email!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: context.pal.muted),
                        ),
                      Text(
                        c.grant == null
                            ? 'Not sharing right now'
                            : grantSummary(c.grant!),
                        style: TextStyle(
                          fontSize: 12,
                          color: context.pal.muted,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            Wrap(
              spacing: 8,
              children: [
                if (!c.hidden || c.grant != null)
                  TextButton(
                    key: Key('share-again-${c.contactRef}'),
                    onPressed: busy ? null : () => shareAgain(c),
                    child: Text(
                      c.grant == null ? 'Share again' : 'Change access',
                    ),
                  ),
                if (c.grant != null)
                  TextButton(
                    key: Key('revoke-${c.contactRef}'),
                    onPressed: busy ? null : () => revoke(c),
                    child: const Text('Stop sharing'),
                  ),
                if (!c.hidden)
                  TextButton(
                    key: Key('hide-${c.contactRef}'),
                    onPressed: busy ? null : () => hide(c),
                    child: const Text('Remove from suggestions'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Most contact suggestions the share dialog lists. They scroll, so the cap
/// only bounds the work; the Android lookup returns the same number.
const maxContactSuggestions = 30;

/// Typed-email field with Android system-contact suggestions. The contact
/// permission prompt only appears when the owner asks for suggestions (just
/// in time); a denial simply leaves manual entry.
class _EmailShareDialog extends StatefulWidget {
  const _EmailShareDialog({required this.source});
  final ContactEmailSource source;
  @override
  State<_EmailShareDialog> createState() => _EmailShareDialogState();
}

class _EmailShareDialogState extends State<_EmailShareDialog> {
  final controller = TextEditingController();
  final _providers = ProviderContainer();
  SharingContactPresentation get _view =>
      _providers.read(sharingContactPresentation.notifier);
  Timer? debounce;

  @override
  void initState() {
    super.initState();
    unawaited(_probe());
  }

  @override
  void dispose() {
    debounce?.cancel();
    _providers.dispose();
    controller.dispose();
    super.dispose();
  }

  Future<void> _probe() async {
    // A bridge failure (host not registered yet) means no suggestions at all.
    bool needed;
    try {
      needed = await widget.source.needsPermission();
    } catch (_) {
      return;
    }
    if (!mounted) return;
    if (needed) {
      _view.offer();
    } else {
      final revision = _view.next();
      unawaited(_suggest(controller.text, revision));
    }
  }

  void _queryChanged(String value) {
    if (_providers.read(sharingContactPresentation).offer) return;
    debounce?.cancel();
    final revision = _view.next();
    debounce = Timer(
      const Duration(milliseconds: 250),
      () => _suggest(value, revision),
    );
  }

  Future<void> _suggest(String query, int revision) async {
    if (!mounted || !_view.isCurrent(revision)) return;
    List<ContactEmailSuggestion> r;
    try {
      r = await widget.source.suggest(query);
    } catch (_) {
      r = const [];
    }
    if (mounted) _view.show(revision, r);
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _build(context, ref.watch(sharingContactPresentation)),
    ),
  );

  Widget _build(BuildContext context, SharingContactView view) => AlertDialog(
    key: const Key('share-email-dialog'),
    title: const Text('Share by email'),
    content: SizedBox(
      width: 360,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            key: const Key('share-email-field'),
            controller: controller,
            autofocus: true,
            keyboardType: TextInputType.emailAddress,
            decoration: const InputDecoration(
              labelText: 'Email address',
              hintText: 'name@example.com',
            ),
            onChanged: _queryChanged,
          ),
          if (view.offer)
            TextButton.icon(
              key: const Key('share-email-suggest'),
              onPressed: () => _suggest(controller.text, _view.next()),
              icon: const Icon(Icons.contacts_outlined),
              label: const Text('Suggest from my contacts'),
            ),
          // Scrolls inside the space the dialog has left, so a short screen or
          // an open keyboard never overflows the dialog.
          if (view.suggestions.isNotEmpty)
            Flexible(
              child: ListView(
                key: const Key('suggestion-list'),
                shrinkWrap: true,
                children: [
                  for (final s in view.suggestions.take(maxContactSuggestions))
                    _suggestionTile(s, () {
                      controller.text = s.email;
                      debounce?.cancel();
                      _view.picked();
                    }),
                ],
              ),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        key: const Key('share-email-next'),
        onPressed: () {
          final v = controller.text.trim();
          if (v.isNotEmpty) Navigator.pop(context, v);
        },
        child: const Text('Next'),
      ),
    ],
  );
}

/// The contact's name is the primary line and the address sits under it as the
/// secondary line. Android reports the address itself as the "name" of a
/// contact that has none, so a name that only repeats the address is dropped
/// and the address is shown once.
@visibleForTesting
String? suggestionName(ContactEmailSuggestion s) {
  final n = s.name?.trim();
  if (n == null ||
      n.isEmpty ||
      n.toLowerCase() == s.email.trim().toLowerCase()) {
    return null;
  }
  return n;
}

Widget _suggestionTile(ContactEmailSuggestion s, VoidCallback onPick) {
  final name = suggestionName(s);
  return Builder(
    builder: (context) {
      final t = Theme.of(context);
      return ListTile(
        key: Key('suggestion-${s.email}'),
        title: Text(
          name ?? s.email,
          key: const Key('suggestion-primary'),
          style: t.textTheme.titleMedium,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: name == null
            ? null
            : Text(
                s.email,
                key: const Key('suggestion-secondary'),
                style: t.textTheme.bodyMedium?.copyWith(
                  color: t.colorScheme.onSurfaceVariant,
                ),
                overflow: TextOverflow.ellipsis,
              ),
        onTap: onPick,
      );
    },
  );
}

/// One modal route across input, pending request, failure and one-time result.
class _CreationFlow extends StatefulWidget {
  final Widget Function(void Function(Future<Widget> Function())) input;
  final String Function(Object) failure;
  final String failureTitle;
  const _CreationFlow({
    required this.input,
    required this.failure,
    required this.failureTitle,
  });
  @override
  State<_CreationFlow> createState() => _CreationFlowState();
}

class _CreationFlowState extends State<_CreationFlow> {
  final _providers = ProviderContainer();
  SharingCreationPresentation get _view =>
      _providers.read(sharingCreationPresentation.notifier);
  // The result can hold a one-time secret. Never copy it to the provider.
  Widget? _result;

  @override
  void dispose() {
    _result = null;
    _providers.dispose();
    super.dispose();
  }

  Future<void> submit(Future<Widget> Function() create) async {
    if (!mounted || !_view.begin()) return;
    _result = null;
    try {
      final next = await create();
      if (mounted) {
        _result = next;
        _view.complete();
      }
    } catch (e) {
      if (mounted) _view.fail(widget.failure(e));
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _build(context, ref.watch(sharingCreationPresentation)),
    ),
  );

  Widget _build(BuildContext context, SharingCreationView view) => PopScope(
    canPop: view.phase != SharingCreationPhase.creating,
    child: view.phase == SharingCreationPhase.creating
        ? const AdaptivePanel(
            key: Key('creation-loading'),
            title: 'Creating...',
            child: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 24,
                    height: 24,
                    child: CircularProgressIndicator(),
                  ),
                  SizedBox(width: 16),
                  Flexible(child: Text('Please wait. Keep this open.')),
                ],
              ),
            ),
          )
        : view.phase == SharingCreationPhase.completed
        ? _result!
        : (view.error != null
              ? AdaptivePanel(
                  key: const Key('sharing-change-failure'),
                  title: widget.failureTitle,
                  onClose: () => Navigator.pop(context),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('Close'),
                    ),
                  ],
                  child: Text(view.error!),
                )
              : widget.input(submit)),
  );
}

class _TermsDialog extends StatefulWidget {
  final String title, confirm;
  final List<ManagedEntry> entries;
  final bool delegation;
  final _Terms? initial;
  final bool askName;
  final void Function(_Terms)? onSubmit;
  const _TermsDialog({
    required this.title,
    required this.confirm,
    required this.entries,
    required this.delegation,
    this.initial,
    this.askName = false,
    this.onSubmit,
  });
  @override
  State<_TermsDialog> createState() => _TermsDialogState();
}

class _TermsDialogState extends State<_TermsDialog> {
  late final _providers = ProviderContainer(
    overrides: [
      sharingTermsPresentation.overrideWith(
        () => SharingTermsPresentation(
          SharingTermsView(
            mode: widget.initial?.mode ?? AccessMode.all,
            delegate: widget.initial?.canDelegate ?? false,
            picked: widget.initial?.entryIds ?? const [],
          ),
        ),
      ),
    ],
  );
  SharingTermsPresentation get _view =>
      _providers.read(sharingTermsPresentation.notifier);
  final name = TextEditingController();

  @override
  void dispose() {
    _providers.dispose();
    name.dispose();
    super.dispose();
  }

  void submit() {
    final view = _providers.read(sharingTermsPresentation);
    final mode = view.mode, picked = view.picked;
    if (mode == AccessMode.deny) {
      _view.setError(
        'Choose all accounts or only selected accounts. Existing access stays unchanged until you save.',
      );
      return;
    }
    if (widget.askName && name.text.trim().isEmpty) {
      _view.setError('Give the profile a name.');
      return;
    }
    if (mode == AccessMode.allow && picked.isEmpty) {
      _view.setError('Choose at least one account.');
      return;
    }
    final terms = _Terms(
      mode,
      mode == AccessMode.all ? const [] : picked.toList(),
      widget.delegation && view.delegate,
      widget.askName ? name.text.trim() : null,
    );
    if (widget.onSubmit != null) {
      widget.onSubmit!(terms);
    } else {
      Navigator.pop(context, terms);
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _build(context, ref.watch(sharingTermsPresentation)),
    ),
  );

  Widget _build(BuildContext context, SharingTermsView view) {
    final mode = view.mode,
        picked = view.picked,
        onlySelected = view.onlySelected;
    final error = view.error;
    return AdaptivePanel(
      key: const Key('terms-dialog'),
      title: widget.title,
      onClose: () => Navigator.pop(context),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('terms-confirm'),
          onPressed: mode == AccessMode.allow && picked.isEmpty ? null : submit,
          child: Text(widget.confirm),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.askName)
            TextField(
              key: const Key('profile-name'),
              controller: name,
              maxLength: 120,
              decoration: const InputDecoration(labelText: 'Name'),
            ),
          if (mode == AccessMode.deny)
            const Text(
              'This share uses legacy exclusions. Choose a new access option explicitly. Nothing changes until you save.',
            ),
          RadioGroup<AccessMode>(
            groupValue: mode,
            onChanged: (value) {
              if (value != null) _view.setMode(value);
            },
            child: Column(
              children: [
                for (final m in [AccessMode.all, AccessMode.allow])
                  RadioListTile<AccessMode>(
                    key: Key('mode-${m.name}'),
                    value: m,
                    contentPadding: EdgeInsets.zero,
                    title: Text(modeLabel(m)),
                    subtitle: m == AccessMode.all
                        ? const Text(
                            'New accounts you add later are shared too.',
                          )
                        : null,
                  ),
              ],
            ),
          ),
          if (mode == AccessMode.allow)
            const Text(
              'Checked accounts are shared. Future accounts are not included.',
            ),
          if (mode == AccessMode.allow)
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '${picked.length} of ${widget.entries.length} accounts selected',
                  key: const Key('picked-count'),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                FilterChip(
                  key: const Key('only-selected'),
                  label: const Text('Show only selected'),
                  selected: onlySelected,
                  onSelected: _view.setOnlySelected,
                ),
              ],
            ),
          if (mode == AccessMode.allow)
            for (final e in widget.entries.where(
              (e) => !onlySelected || picked.contains(e.id),
            ))
              // The selected fill is primaryContainer, and ListTile's selected
              // tint paints the label in primary - nearly the same green as the
              // fill in the dark theme, which hid the account name (#332). Pin
              // the on-container color instead of taking the selected tint.
              CheckboxListTile(
                key: Key('pick-${e.id}'),
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                tileColor: picked.contains(e.id)
                    ? Theme.of(context).colorScheme.primaryContainer
                    : null,
                title: DefaultTextStyle.merge(
                  style: picked.contains(e.id)
                      ? TextStyle(
                          color: Theme.of(context)
                              .colorScheme
                              .onPrimaryContainer,
                        )
                      : null,
                  child: Text(e.service),
                ),
                subtitle: e.account.isEmpty
                    ? null
                    : DefaultTextStyle.merge(
                        style: picked.contains(e.id)
                            ? TextStyle(
                                color: Theme.of(context)
                                    .colorScheme
                                    .onPrimaryContainer,
                              )
                            : null,
                        child: Text(e.account),
                      ),
                value: picked.contains(e.id),
                onChanged: (v) => _view.setPicked(e.id, v == true),
              ),
          if (widget.delegation)
            SwitchListTile(
              key: const Key('delegate-switch'),
              contentPadding: EdgeInsets.zero,
              title: const Text('They can share it with their machines'),
              subtitle: const Text(
                'Their machine profiles can never reach more than you give '
                'them, and stop when you stop sharing.',
              ),
              value: view.delegate,
              onChanged: _view.setDelegate,
            ),
          if (error.isNotEmpty)
            OtpNotice(
              message: error,
              key: const Key('terms-error'),
              dismiss: OtpNoticeDismiss.manual,
            ),
        ],
      ),
    );
  }
}

class _ExpiryDialog extends StatelessWidget {
  final void Function(Duration)? onChoice;
  const _ExpiryDialog({this.onChoice});
  static const choices = <(String, Duration)>[
    ('30 days', Duration(days: 30)),
    ('90 days', Duration(days: 90)),
    ('1 year (recommended)', Duration(days: 365)),
    ('2 years', Duration(days: 730)),
    ('Never expires', Duration.zero),
  ];
  @override
  Widget build(BuildContext context) => SimpleDialog(
    key: const Key('expiry-dialog'),
    title: const Text('Token lifetime'),
    children: [
      for (final c in choices)
        SimpleDialogOption(
          key: Key('expiry-${c.$2.inDays}'),
          onPressed: () =>
              onChoice != null ? onChoice!(c.$2) : Navigator.pop(context, c.$2),
          child: Text(c.$1),
        ),
    ],
  );
}

class _SecretDialog extends StatefulWidget {
  final String title, secret, note;
  final String valueLabel;
  final String? qr;
  final Future<void> Function(String) copy;
  final Future<void> Function(String)? share;
  const _SecretDialog({
    super.key,
    required this.title,
    required this.secret,
    required this.note,
    required this.copy,
    this.qr,
    this.share,
    this.valueLabel = 'link',
  });
  @override
  State<_SecretDialog> createState() => _SecretDialogState();
}

class _SecretDialogState extends State<_SecretDialog> {
  final _providers = ProviderContainer();
  SharingSecretPresentation get _view =>
      _providers.read(sharingSecretPresentation.notifier);

  @override
  void dispose() {
    _providers.dispose();
    super.dispose();
  }

  Future<void> _share() async {
    if (!mounted || !_view.startSharing()) return;
    try {
      await widget.share!(widget.secret);
    } catch (_) {
      try {
        await widget.copy(widget.secret);
        if (mounted) _view.fallback(SharingSecretNotice.copiedInstead);
      } catch (_) {
        if (mounted) _view.fallback(SharingSecretNotice.manualCopy);
      }
    } finally {
      if (mounted) _view.finishSharing();
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _build(context, ref.watch(sharingSecretPresentation)),
    ),
  );

  Widget _build(BuildContext context, SharingSecretView view) => AlertDialog(
    title: Text(widget.title),
    content: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.note, style: const TextStyle(fontSize: 12)),
            const SizedBox(height: 12),
            if (widget.qr != null) ...[
              Center(child: QrView(widget.qr!)),
              const SizedBox(height: 12),
            ],
            SelectableText(widget.secret, key: const Key('secret-text')),
            if (view.notice != null) ...[
              const SizedBox(height: 8),
              OtpNotice(
                key: const Key('share-notice'),
                severity: view.notice == SharingSecretNotice.copiedInstead
                    ? OtpNoticeSeverity.warning
                    : OtpNoticeSeverity.error,
                message: view.notice == SharingSecretNotice.copiedInstead
                    ? 'Sharing could not open, so the ${widget.valueLabel} was copied instead.'
                    : 'Sharing and copying failed. Select the ${widget.valueLabel} to copy it manually.',
                dismiss: OtpNoticeDismiss.manual,
              ),
            ],
          ],
        ),
      ),
    ),
    actions: [
      if (widget.share != null)
        TextButton(
          key: const Key('secret-share'),
          onPressed: view.sharing ? null : _share,
          child: const Text('Share'),
        ),
      TextButton(
        key: const Key('secret-copy'),
        onPressed: () async {
          await widget.copy(widget.secret);
          if (mounted) _view.copied();
        },
        child: Text(view.copied ? 'Copied' : 'Copy'),
      ),
      FilledButton(
        key: const Key('secret-done'),
        onPressed: () => Navigator.pop(context),
        child: const Text('Done'),
      ),
    ],
  );
}
