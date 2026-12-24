import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'account_security/listenable_projection.dart';
import 'account_security/modal_draft.dart';
import 'account_security/scoped_read.dart';
import 'offline_gate.dart';
import 'otp_error.dart';
import 'otp_notice.dart';

import 'package:material_ui/material_ui.dart';

import 'device_brand_icon.dart';
import 'recovery_contract.dart';
import 'settings_hub.dart'
    show RedactedText, SettingsSwitchLoading, settingsDialogConstraints;

const _emailCopy =
    'If enabled, request recovery and verify your email. The 7-day wait starts after verification.';

String recoveryDate(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
  const m = [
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
  String two(int v) => v.toString().padLeft(2, '0');
  return '${d.day} ${m[d.month - 1]} ${d.year}, ${two(d.hour)}:${two(d.minute)}';
}

/// Recovery controls for a signed-in account. Every change asks for a fresh
/// passkey check through the bridge; nothing here approves from another device.
enum RecoverySection { passkeys, devices, emailRecovery }

typedef OfflineDeviceProof = ({
  Listenable changes,
  bool Function(String owner, String device) read,
});

final _offlineDeviceReadable = Provider.autoDispose
    .family<bool, (OfflineDeviceProof, String, String)>((ref, input) {
      final (proof, owner, device) = input;
      return watchProjection(
        ref,
        proof.changes,
        () => proof.read(owner, device),
      );
    });

class RecoveryPanel extends StatelessWidget {
  final RecoveryBridge bridge;
  final bool extraVerificationEnabled;

  /// Which parts to show. The default shows everything under a "Recovery"
  /// title, as the panel always did. The settings pages pick their parts.
  final Set<RecoverySection> sections;

  /// Shown with the email-only recovery switch, before it.
  final Widget? beforeEmailRecovery;

  /// When set, each part is drawn as a titled card the host styles.
  final Widget Function(String title, List<Widget> children)? sectionCard;

  /// Dedicated stable section identity, independent of its displayed title.
  final Widget Function(List<Widget> children)? devicesCard;

  /// Last status this sign-in read, kept by the host across leaving and
  /// returning to the page. Display only: the live read starts at once and
  /// controls stay disabled until it lands, so it never authorizes anything.
  final RecoveryStatus? cachedStatus;

  /// Called with every status a live read lands.
  final void Function(RecoveryStatus status)? onStatus;

  /// The app knows there is no connection (paused session or offline
  /// workspace). The panel shows only what it already has - a cached or
  /// loaded status, else static copy with no controls - and starts no read
  /// until the flag lifts, so nothing spins or errors just from being
  /// offline. The host dims and blocks the section on top of this.
  final bool offline;

  /// Evidence from the current local workspace; never inferred from which
  /// sessions the server reports as registered for offline setup.
  final OfflineDeviceProof? offlineDeviceProof;
  final String? offlineDeviceOwner;

  const RecoveryPanel({
    super.key,
    required this.bridge,
    this.extraVerificationEnabled = false,
    this.sections = const {
      RecoverySection.passkeys,
      RecoverySection.devices,
      RecoverySection.emailRecovery,
    },
    this.beforeEmailRecovery,
    this.sectionCard,
    this.devicesCard,
    this.cachedStatus,
    this.onStatus,
    this.identity,
    this.refreshListenable,
    this.offline = false,
    this.offlineDeviceProof,
    this.offlineDeviceOwner,
  });
  bool get _all => sections.length == RecoverySection.values.length;

  /// Fires when something outside this panel changed the account state it
  /// shows (for example an offline enrollment completing on the same page):
  /// the panel re-reads instead of showing the stale snapshot.
  final Listenable? refreshListenable;

  /// A sign-in lifetime, not just the account. The same bridge can be reused
  /// by the next sign-in and must never serve its prior snapshot or action.
  final Object? identity;

  @override
  Widget build(BuildContext context) => ProviderScope(
    child: _RecoveryPanelView(key: ValueKey(identity), config: this),
  );
}

class _RecoveryPanelView extends ConsumerStatefulWidget {
  const _RecoveryPanelView({super.key, required this.config});
  final RecoveryPanel config;

  @override
  ConsumerState<_RecoveryPanelView> createState() => _RecoveryPanelState();
}

typedef _ConfirmationEpoch = ({int action, int read});

typedef _ActionState = ({
  bool running,
  String message,
  bool error,
  RecoverySection? section,
});

final class _RecoveryAction extends Notifier<_ActionState> {
  @override
  _ActionState build() =>
      (running: false, message: '', error: false, section: null);

  void begin() =>
      state = (running: true, message: '', error: false, section: null);

  void finish(String message, bool error, RecoverySection? section) => state = (
    running: false,
    message: message,
    error: error,
    section: section,
  );
}

class _RecoveryPanelState extends ConsumerState<_RecoveryPanelView> {
  RecoveryPanel get config => widget.config;
  late NotifierProvider<
    ScopedAccountRead<RecoveryStatus>,
    ScopedReadState<RecoveryStatus>
  >
  _statusProvider;
  late NotifierProvider<_RecoveryAction, _ActionState> _actionProvider;
  _ActionState get _action => ref.read(_actionProvider);
  bool get _acting => _action.running;
  RecoveryStatus? get status => ref.read(_statusProvider).value;
  bool get busy => _acting || ref.read(_statusProvider).loading;
  bool get failed => ref.read(_statusProvider).failed;
  bool get canAct => !busy && !failed && !config.offline && status != null;
  String get message => _action.message;
  bool get messageIsError => _action.error;
  RecoverySection? get messageSection => _action.section;
  int _actionEpoch = 0, _readGeneration = 0;

  _ConfirmationEpoch get _confirmationEpoch =>
      (action: _actionEpoch, read: _readGeneration);

  @override
  void initState() {
    super.initState();
    config.refreshListenable?.addListener(_onExternalRefresh);
    _bindAction();
    _bindStatus(config.cachedStatus);
  }

  void _bindAction() {
    _actionProvider = NotifierProvider.autoDispose(_RecoveryAction.new);
  }

  void _bindStatus(RecoveryStatus? cached) {
    _readGeneration++;
    final bridge = config.bridge;
    late final NotifierProvider<
      ScopedAccountRead<RecoveryStatus>,
      ScopedReadState<RecoveryStatus>
    >
    provider;
    provider = NotifierProvider.autoDispose(
      () => ScopedAccountRead(
        cached: cached,
        initiallyLoading: !config.offline,
        read: bridge.recoveryStatus,
        current: () =>
            mounted &&
            identical(provider, _statusProvider) &&
            identical(bridge, config.bridge) &&
            !config.offline,
      ),
    );
    _statusProvider = provider;
    if (!config.offline) {
      // Widget lifecycle hooks may not synchronously write provider state.
      scheduleMicrotask(() {
        if (mounted && identical(provider, _statusProvider)) unawaited(load());
      });
    }
  }

  @override
  void didUpdateWidget(covariant _RecoveryPanelView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.config;
    if (!identical(old.refreshListenable, config.refreshListenable)) {
      old.refreshListenable?.removeListener(_onExternalRefresh);
      config.refreshListenable?.addListener(_onExternalRefresh);
    }
    if (!identical(old.bridge, config.bridge)) {
      _actionEpoch++;
      _bindAction();
      _bindStatus(null);
    } else if (old.offline != config.offline) {
      // Let any already-sent mutation settle. Reconnect must not let a
      // second one start while the first is still in flight.
      if (!_acting) _actionEpoch++;
      _bindStatus(status ?? config.cachedStatus);
    } else if (config.offline &&
        !identical(old.cachedStatus, config.cachedStatus)) {
      _bindStatus(config.cachedStatus);
    }
  }

  void _onExternalRefresh() {
    if (!mounted || _acting || config.offline) return;
    _readGeneration++;
    // Enrollment can emit while its parent is rebuilding. Keep all writes to
    // the provider out of widget lifecycle/build callbacks.
    final provider = _statusProvider;
    scheduleMicrotask(() {
      if (mounted && identical(provider, _statusProvider) && !_acting) {
        unawaited(load());
      }
    });
  }

  @override
  void dispose() {
    config.refreshListenable?.removeListener(_onExternalRefresh);
    _actionEpoch++;
    super.dispose();
  }

  Future<void> load() {
    // A dialog belongs to the status from which it opened. Even a completed
    // same-session reread does not renew that confirmation. Do not change the
    // action epoch here: a request already sent still owns its result.
    _readGeneration++;
    return ref.read(_statusProvider.notifier).refresh();
  }

  Future<void> act(
    Future<void> Function() action,
    String done, {
    required _ConfirmationEpoch confirmation,
    RecoverySection? section,
  }) async {
    // Check at dispatch, not only when a dialog closes: returning through an
    // awaited modal may allow a status signal to run before this callback.
    if (!mounted || confirmation != _confirmationEpoch || !canAct) return;
    final mine = ++_actionEpoch;
    final actionState = ref.read(_actionProvider.notifier);
    actionState.begin();
    var result = done;
    var failedAction = false;
    try {
      await action();
    } on RecoveryRefused {
      failedAction = true;
      // Generic on purpose: a refusal, a cancelled check and a stale change
      // look the same to the person.
      result = 'That request was not accepted. Check the lists below, then try again if needed.';
    } catch (_) {
      failedAction = true;
      // Anything else could have committed. Never claim it did not.
      result = 'We could not confirm that change. It may have gone through. Check the lists below before trying again.';
    }
    if (!mounted || mine != _actionEpoch) return;
    actionState.finish(result, failedAction, section);
    await load();
  }

  Future<_ConfirmationEpoch?> confirm(
    String title,
    String body,
    String action,
  ) async {
    if (!mounted || !canAct) return null;
    final mine = _confirmationEpoch;
    final r = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        constraints: settingsDialogConstraints,
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: Text(action),
          ),
        ],
      ),
    );
    return r == true ? mine : null;
  }

  Future<void> enable() async {
    if (!mounted || !canAct) return;
    final mine = _confirmationEpoch;
    final delayDays = status!.delayDays;
    final consent = modalDraft(false);
    final go = await showDialog<bool>(
      context: context,
      builder: (_) => ProviderScope(
        child: Consumer(
          builder: (c, ref, _) {
            final accepted = ref.watch(consent);
            return AlertDialog(
              constraints: settingsDialogConstraints,
              title: const Text('Allow email-only recovery?'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'If you lose every passkey and device, you could regain access using only your email, after a $delayDays-day wait. '
                      'Anyone who controls your mailbox could also start this, even if extra verification is on. You can cancel while it waits, but only from a signed-in passkey device.',
                    ),
                    const SizedBox(height: 8),
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: accepted,
                      onChanged: (v) =>
                          ref.read(consent.notifier).update(v == true),
                      title: const Text(
                        'I understand this lowers protection if my email is compromised.',
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(c, false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: accepted ? () => Navigator.pop(c, true) : null,
                  child: const Text('Turn on'),
                ),
              ],
            );
          },
        ),
      ),
    );
    if (go != true) return;
    await act(
      () => config.bridge.recoveryChange(
        const RecoveryChange(RecoveryKind.emailEscapeOn, warningAccepted: true),
      ),
      // The switch already shows the state; no extra notice.
      '',
      confirmation: mine,
    );
  }

  Future<void> disable() async {
    final consent = await confirm(
      'Turn off email-only recovery?',
      'Any waiting recovery request is canceled. You will confirm with a passkey.',
      'Turn off',
    );
    if (consent == null) return;
    await act(
      () => config.bridge.recoveryChange(
        const RecoveryChange(RecoveryKind.emailEscapeOff),
      ),
      '',
      confirmation: consent,
    );
  }

  Future<void> renamePasskey(RecoveryPasskey p) async {
    if (!mounted || !canAct || !status!.passkeys.contains(p)) return;
    final mine = _confirmationEpoch;
    final draft = modalDraft(p.label ?? '');
    final name = await showDialog<String>(
      context: context,
      builder: (_) => ProviderScope(
        child: Consumer(
          builder: (d, ref, _) {
            ref.watch(draft);
            return AlertDialog(
              constraints: const BoxConstraints(maxWidth: 400),
              title: const Text('Name this passkey'),
              content: TextFormField(
                initialValue: p.label ?? '',
                autofocus: true,
                maxLength: passkeyLabelMax,
                textInputAction: TextInputAction.done,
                decoration: InputDecoration(
                  hintText: p.provider ?? 'Passkey',
                  helperText:
                      'Only shown to you. Leave empty to remove the name.',
                  helperMaxLines: 3,
                ),
                onChanged: ref.read(draft.notifier).update,
                onFieldSubmitted: (_) =>
                    Navigator.pop(d, ref.read(draft).trim()),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(d),
                  child: const Text('Cancel'),
                ),
                FilledButton.icon(
                  onPressed: () => Navigator.pop(d, ref.read(draft).trim()),
                  icon: const Icon(Icons.check),
                  label: const Text('Save'),
                ),
              ],
            );
          },
        ),
      ),
    );
    if (name == null) return;
    final next = name.isEmpty ? null : name;
    if (next == p.label) return;
    await act(
      () => (config.bridge as PasskeyLabelBridge).renamePasskey(p.id, next),
      next == null ? 'Name removed.' : 'Name saved.',
      confirmation: mine,
    );
  }

  /// The only passkey cannot be removed: say why only when asked.
  Future<void> explainLastPasskey() => showDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      constraints: const BoxConstraints(maxWidth: 400),
      title: const Text('This is your only passkey'),
      content: const Text(
        'Removing a passkey needs a different passkey of yours to confirm, so your only passkey cannot be removed. Add another passkey first.',
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.pop(c),
          child: const Text('OK'),
        ),
      ],
    ),
  );

  Future<void> removePasskey(RecoveryPasskey p) async {
    if (!mounted ||
        !canAct ||
        !status!.passkeys.contains(p) ||
        status!.passkeys.length < 2) {
      return;
    }
    final consent = await confirm(
      'Remove this passkey?',
      'You will confirm this with a passkey. If it cannot be removed, nothing changes.',
      'Remove',
    );
    if (consent == null) return;
    await act(
      () => config.bridge.recoveryChange(
        RecoveryChange(RecoveryKind.passkeyRevoke, target: p.id),
      ),
      'Passkey removed.',
      confirmation: consent,
    );
  }

  Future<void> signOutDevice(RecoverySession s) async {
    if (!mounted || !canAct || !status!.sessions.contains(s)) return;
    final consent = await confirm(
      'Sign out this device?',
      'Synced data stays in your account. '
          "Changes that haven't synced from this device may be lost.",
      'Sign out',
    );
    if (consent == null) return;
    await act(
      () => config.bridge.recoveryChange(
        RecoveryChange(RecoveryKind.sessionRevoke, target: s.id),
      ),
      'Device signed out.',
      confirmation: consent,
      section: RecoverySection.devices,
    );
  }

  Future<void> cancelRequest(EmailRecoveryRequest r) async {
    if (!mounted || !canAct || status?.request?.requestId != r.requestId) {
      return;
    }
    await act(
      () => config.bridge.recoveryCancelRequest(r.requestId),
      'Recovery request canceled.',
      confirmation: _confirmationEpoch,
    );
  }

  List<Widget> _groups(RecoveryStatus s) {
    final card = config.sectionCard;
    final passkeyKids = <Widget>[
      for (final p in s.passkeys)
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: card == null ? const Icon(Icons.key) : null,
          title: Text(p.title),
          subtitle: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // The provider is a hint, so it sits under a name the person set.
              if (p.label != null && p.provider != null) Text(p.provider!),
              Text('Added ${recoveryDate(p.createdAt)}'),
              Text(
                p.lastUsedAt == null
                    ? 'Not used yet'
                    : 'Last used ${recoveryDate(p.lastUsedAt!)}',
              ),
            ],
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (config.bridge is PasskeyLabelBridge)
                IconButton(
                  tooltip: 'Rename passkey',
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: canAct ? () => renamePasskey(p) : null,
                ),
              IconButton(
                tooltip: 'Remove passkey',
                icon: const Icon(Icons.delete_outline),
                onPressed: !canAct
                    ? null
                    : s.passkeys.length < 2
                    ? explainLastPasskey
                    : () => removePasskey(p),
              ),
            ],
          ),
        ),
      if (s.passkeys.isEmpty)
        const Text(
          'Add a passkey before changing recovery settings or signing out another device.',
          style: TextStyle(fontSize: 12),
        ),
    ];
    final deviceKids = <Widget>[
      if (message.isNotEmpty && messageSection == RecoverySection.devices)
        _actionFeedback(),
      for (final d in s.sessions)
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: DeviceBrandIcon(
            brand: deviceBrandOf(d),
            fallback: d.clientKind == 'android'
                ? Icons.phone_android
                : Icons.language,
          ),
          title: Consumer(
            builder: (context, ref, _) {
              final proof = config.offlineDeviceProof;
              final owner = config.offlineDeviceOwner;
              final worksOffline =
                  d.current &&
                  d.worksOffline &&
                  proof != null &&
                  owner != null &&
                  ref.watch(_offlineDeviceReadable((proof, owner, d.id)));
              return Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(d.title),
                  if (worksOffline) const _OfflineTag(),
                ],
              );
            },
          ),
          subtitle: Text(
            [
                  if (d.current) 'This device',
                  'signed in ${recoveryDate(d.createdAt)}',
                  if (d.lastUsedAt != null)
                    'last used ${recoveryDate(d.lastUsedAt!)}',
                ]
                .join(', ')
                .replaceFirstMapped(RegExp(r'^.'), (m) => m[0]!.toUpperCase()),
          ),
          trailing: d.current
              ? null
              : IconButton(
                  tooltip: 'Sign out this device',
                  icon: const Icon(Icons.logout),
                  onPressed: canAct ? () => signOutDevice(d) : null,
                ),
        ),
    ];
    final emailKids = <Widget>[
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Email-only recovery'),
        // The same static description loading and loaded: the switch carries
        // the state. The notice below explains how the two protections interact.
        subtitle: const Text(_emailCopy),
        value: s.escapeEnabled,
        // No writes while offline: the switch shows the last known state,
        // disabled. The host gate blocks the whole section on top of this.
        onChanged: canAct ? (on) => on ? enable() : disable() : null,
      ),
      // Always shown, loading and loaded: the text is conditional ("If
      // Email-only recovery is on"), so it is true in every state and the
      // card does not change height when the state arrives.
      const Padding(
        padding: EdgeInsets.only(top: 8),
        child: RecoveryProtectionNotice(),
      ),
      if (!config.bridge.enrolledClientApprovalAvailable)
        const Padding(
          padding: EdgeInsets.only(top: 4),
          child: Text(
            'Approval from another enrolled device is unavailable.',
            style: TextStyle(fontSize: 12),
          ),
        ),
    ];
    final lead = config.beforeEmailRecovery;
    final hasP = config.sections.contains(RecoverySection.passkeys);
    final hasD = config.sections.contains(RecoverySection.devices);
    final hasE = config.sections.contains(RecoverySection.emailRecovery);
    if (card != null) {
      return [
        if (hasE || lead != null)
          card('Protection', [
            ?lead,
            if (hasE)
              OfflineGate(
                offline: config.offline,
                child: Column(children: emailKids),
              ),
          ]),
        if (hasP) card('Passkeys', passkeyKids),
        if (hasD)
          config.devicesCard?.call(deviceKids) ??
              card('Signed-in devices', deviceKids),
      ];
    }
    return [
      if (hasP) ...[
        const Text('Passkeys', style: TextStyle(fontWeight: FontWeight.w700)),
        ...passkeyKids,
      ],
      if (hasD) ...[
        const SizedBox(height: 12),
        const Text(
          'Signed-in devices',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        ...deviceKids,
      ],
      ?lead,
      if (hasE) ...[const SizedBox(height: 12), ...emailKids],
    ];
  }

  List<Widget> loadingGroups() {
    final card = config.sectionCard;
    if (card == null) return const [];
    return [
      if (config.sections.contains(RecoverySection.emailRecovery) ||
          config.beforeEmailRecovery != null)
        card('Protection', [
          ?config.beforeEmailRecovery,
          OfflineGate(
            offline: config.offline,
            child: Column(
              children: [
                // Static copy never skeletonizes: only the state loads, as a spinner.
                // After a failed read the retry row below is the only state; a
                // spinner would animate forever.
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Email-only recovery'),
                  subtitle: const Text(_emailCopy),
                  // After a failed read the retry row is the only state, and
                  // offline the section is simply unavailable: a spinner would
                  // animate forever in both cases.
                  trailing: failed || config.offline
                      ? null
                      : const SettingsSwitchLoading(),
                ),
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: RecoveryProtectionNotice(),
                ),
                if (!config.bridge.enrolledClientApprovalAvailable)
                  const Padding(
                    padding: EdgeInsets.only(top: 4),
                    child: Text(
                      'Approval from another enrolled device is unavailable.',
                      style: TextStyle(fontSize: 12),
                    ),
                  ),
              ],
            ),
          ),
        ]),
      if (config.sections.contains(RecoverySection.passkeys))
        card('Passkeys', const [
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: RedactedText('Passkey added 5 Nov 2026, 10:38'),
            subtitle: RedactedText('Last used 25 Nov 2026, 09:38'),
          ),
        ]),
      if (config.sections.contains(RecoverySection.devices))
        (config.devicesCard ??
            (children) => card('Signed-in devices', children))(const [
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: RedactedText('Signed in 19 Nov 2026, 10:44'),
            subtitle: RedactedText('web, last used 25 Nov 2026, 07:44'),
          ),
        ]),
    ];
  }

  Widget _actionFeedback() => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: OtpError(
      message,
      key: const Key('recovery-message'),
      notice: !messageIsError,
    ),
  );

  @override
  Widget build(BuildContext context) {
    ref.watch(_statusProvider);
    ref.watch(_actionProvider);
    ref.listen(_statusProvider, (old, next) {
      if (old?.loading == true &&
          !next.loading &&
          !next.failed &&
          !config.offline &&
          next.value != null) {
        config.onStatus?.call(next.value!);
      }
    });
    final s = status;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (config._all && config.sectionCard == null) ...[
          const Text(
            'Recovery',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
        ],
        if (busy && s == null && config.sectionCard == null && !config.offline)
          const LinearProgressIndicator(),
        // A load failure leads the panel: the notice and its retry sit
        // directly above the section they concern, never stranded below
        // every card. Offline there is no error to show at all - the
        // page-level status card already says why sections are disabled.
        if (failed && !config.offline)
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const OtpNotice(
                key: Key('recovery-load-failed'),
                message: 'Recovery settings could not load.',
                dismiss: OtpNoticeDismiss.manual,
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: busy ? null : load,
                icon: const Icon(Icons.refresh),
                label: const Text('Try again'),
              ),
              const SizedBox(height: 8),
            ],
          ),
        if (s == null) ...loadingGroups(),
        if (message.isNotEmpty &&
            (messageSection != RecoverySection.devices || s == null))
          _actionFeedback(),
        if (s != null) ...[
          if (s.request != null)
            OfflineGate(
              offline: config.offline,
              child: Card(
                key: const Key('recovery-request'),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Email recovery requested',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'It can be completed from ${recoveryDate(s.request!.availableAt)}. '
                        'If this was not you, cancel it now and review your passkeys and devices.',
                      ),
                      OutlinedButton.icon(
                        onPressed: canAct
                            ? () => cancelRequest(s.request!)
                            : null,
                        icon: const Icon(Icons.cancel_outlined),
                        label: const Text('Cancel recovery request'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ..._groups(s),
        ],
      ],
    );
  }
}

/// The offline-capable marker on a device tile: a real tag, not subtitle
/// text. Outlined rather than filled: a capability note, not a status alarm.
class _OfflineTag extends StatelessWidget {
  const _OfflineTag();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: 'Authenticator codes work offline on this device',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          border: Border.all(color: scheme.outline),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.offline_bolt_outlined,
              size: 14,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                'Works offline',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
