import 'offline_gate.dart';
import 'otp_error.dart';
import 'otp_notice.dart';

import 'package:material_ui/material_ui.dart';

import 'device_brand_icon.dart';
import 'recovery_contract.dart';
import 'settings_hub.dart' show RedactedText, SettingsSwitchLoading, settingsDialogConstraints;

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

class RecoveryPanel extends StatefulWidget {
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

  /// The same scoped local negative that drives the Codes readiness notice.
  /// Only suppresses the current row's badge; unknown and remote rows still
  /// show the server-reported setup, and local readiness cannot add a badge.
  final bool currentDeviceOfflineNotReady;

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
    this.refreshListenable,
    this.offline = false,
    this.currentDeviceOfflineNotReady = false,
  });
  bool get _all => sections.length == RecoverySection.values.length;

  /// Fires when something outside this panel changed the account state it
  /// shows (for example an offline enrollment completing on the same page):
  /// the panel re-reads instead of showing the stale snapshot.
  final Listenable? refreshListenable;

  @override
  State<RecoveryPanel> createState() => _RecoveryPanelState();
}

class _RecoveryPanelState extends State<RecoveryPanel> {
  RecoveryStatus? status;
  bool busy = false, failed = false;
  String message = '';
  bool messageIsError = false;
  RecoverySection? messageSection;
  int epoch = 0;

  @override
  void initState() {
    super.initState();
    status = widget.cachedStatus;
    widget.refreshListenable?.addListener(_onExternalRefresh);
    if (!widget.offline) load();
  }

  @override
  void didUpdateWidget(covariant RecoveryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.refreshListenable, widget.refreshListenable)) {
      oldWidget.refreshListenable?.removeListener(_onExternalRefresh);
      widget.refreshListenable?.addListener(_onExternalRefresh);
    }
    if (!identical(oldWidget.bridge, widget.bridge)) {
      epoch++;
      status = null;
      failed = false;
      message = '';
      if (!widget.offline) load();
    } else if (oldWidget.offline && !widget.offline) {
      // Back online: read fresh rather than keep the static offline state.
      failed = false;
      load();
    } else if (widget.offline &&
        !identical(oldWidget.cachedStatus, widget.cachedStatus)) {
      // No read runs while offline; adopt the host's newer cached state.
      status = widget.cachedStatus;
    }
  }

  void _onExternalRefresh() {
    if (mounted && !busy && !widget.offline) load();
  }

  @override
  void dispose() {
    widget.refreshListenable?.removeListener(_onExternalRefresh);
    epoch++;
    super.dispose();
  }

  Future<void> load() async {
    final mine = ++epoch;
    setState(() => busy = true);
    try {
      final s = await widget.bridge.recoveryStatus();
      if (!mounted || mine != epoch) return;
      setState(() {
        status = s;
        failed = false;
      });
      widget.onStatus?.call(s);
    } catch (_) {
      if (!mounted || mine != epoch) return;
      setState(() {
        failed = true;
      });
    } finally {
      if (mounted && mine == epoch) setState(() => busy = false);
    }
  }

  Future<void> act(
    Future<void> Function() action,
    String done, {
    RecoverySection? section,
  }) async {
    if (!mounted) return;
    final mine = ++epoch;
    setState(() {
      busy = true;
      message = '';
    });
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
    if (!mounted || mine != epoch) return;
    setState(() {
      message = result;
      messageIsError = failedAction;
      messageSection = section;
    });
    await load();
  }

  Future<bool> confirm(String title, String body, String action) async {
    final mine = epoch;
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
    return r == true && mounted && mine == epoch;
  }

  Future<void> enable() async {
    final mine = epoch;
    final delayDays = status!.delayDays;
    var accepted = false;
    final go = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, set) => AlertDialog(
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
                  onChanged: (v) => set(() => accepted = v == true),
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
        ),
      ),
    );
    if (go != true || !mounted || mine != epoch) return;
    await act(
      () => widget.bridge.recoveryChange(
        const RecoveryChange(RecoveryKind.emailEscapeOn, warningAccepted: true),
      ),
      // The switch already shows the state; no extra notice.
      '',
    );
  }

  Future<void> disable() async {
    if (!await confirm(
      'Turn off email-only recovery?',
      'Any waiting recovery request is canceled. You will confirm with a passkey.',
      'Turn off',
    )) {
      return;
    }
    await act(
      () => widget.bridge.recoveryChange(
        const RecoveryChange(RecoveryKind.emailEscapeOff),
      ),
      '',
    );
  }

  Future<void> renamePasskey(RecoveryPasskey p) async {
    final mine = epoch;
    final c = TextEditingController(text: p.label ?? '');
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        constraints: const BoxConstraints(maxWidth: 400),
        title: const Text('Name this passkey'),
        content: TextField(
          controller: c,
          autofocus: true,
          maxLength: passkeyLabelMax,
          textInputAction: TextInputAction.done,
          decoration: InputDecoration(
            hintText: p.provider ?? 'Passkey',
            helperText: 'Only shown to you. Leave empty to remove the name.',
            helperMaxLines: 3,
          ),
          onSubmitted: (_) => Navigator.pop(d, true),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(d, true),
            icon: const Icon(Icons.check),
            label: const Text('Save'),
          ),
        ],
      ),
    );
    // Not disposed here: the closing dialog still draws with it.
    final name = c.text.trim();
    if (ok != true || !mounted || mine != epoch) return;
    final next = name.isEmpty ? null : name;
    if (next == p.label) return;
    await act(
      () => (widget.bridge as PasskeyLabelBridge).renamePasskey(p.id, next),
      next == null ? 'Name removed.' : 'Name saved.',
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
    if (!await confirm(
      'Remove this passkey?',
      'You will confirm this with a passkey. If it cannot be removed, nothing changes.',
      'Remove',
    )) {
      return;
    }
    await act(
      () => widget.bridge.recoveryChange(
        RecoveryChange(RecoveryKind.passkeyRevoke, target: p.id),
      ),
      'Passkey removed.',
    );
  }

  Future<void> signOutDevice(RecoverySession s) async {
    if (!await confirm(
      'Sign out this device?',
      'Synced data stays in your account. '
          "Changes that haven't synced from this device may be lost.",
      'Sign out',
    )) {
      return;
    }
    await act(
      () => widget.bridge.recoveryChange(
        RecoveryChange(RecoveryKind.sessionRevoke, target: s.id),
      ),
      'Device signed out.',
      section: RecoverySection.devices,
    );
  }

  Future<void> cancelRequest(EmailRecoveryRequest r) => act(
    () => widget.bridge.recoveryCancelRequest(r.requestId),
    'Recovery request canceled.',
  );

  List<Widget> _groups(RecoveryStatus s) {
    final card = widget.sectionCard;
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
              if (widget.bridge is PasskeyLabelBridge)
                IconButton(
                  tooltip: 'Rename passkey',
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: busy ? null : () => renamePasskey(p),
                ),
              IconButton(
                tooltip: 'Remove passkey',
                icon: const Icon(Icons.delete_outline),
                onPressed: busy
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
          title: Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(d.title),
              if (d.worksOffline &&
                  !(d.current && widget.currentDeviceOfflineNotReady))
                const _OfflineTag(),
            ],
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
                  onPressed: busy ? null : () => signOutDevice(d),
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
        onChanged: busy || widget.offline
            ? null
            : (on) => on ? enable() : disable(),
      ),
      // Always shown, loading and loaded: the text is conditional ("If
      // Email-only recovery is on"), so it is true in every state and the
      // card does not change height when the state arrives.
      const Padding(
        padding: EdgeInsets.only(top: 8),
        child: RecoveryProtectionNotice(),
      ),
      if (!widget.bridge.enrolledClientApprovalAvailable)
        const Padding(
          padding: EdgeInsets.only(top: 4),
          child: Text(
            'Approval from another enrolled device is unavailable.',
            style: TextStyle(fontSize: 12),
          ),
        ),
    ];
    final lead = widget.beforeEmailRecovery;
    final hasP = widget.sections.contains(RecoverySection.passkeys);
    final hasD = widget.sections.contains(RecoverySection.devices);
    final hasE = widget.sections.contains(RecoverySection.emailRecovery);
    if (card != null) {
      return [
        if (hasE || lead != null)
          card('Protection', [
            ?lead,
            if (hasE)
              OfflineGate(
                offline: widget.offline,
                child: Column(children: emailKids),
              ),
          ]),
        if (hasP) card('Passkeys', passkeyKids),
        if (hasD)
          widget.devicesCard?.call(deviceKids) ??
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
    final card = widget.sectionCard;
    if (card == null) return const [];
    return [
      if (widget.sections.contains(RecoverySection.emailRecovery) ||
          widget.beforeEmailRecovery != null)
        card('Protection', [
          ?widget.beforeEmailRecovery,
          OfflineGate(
            offline: widget.offline,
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
                  trailing: failed || widget.offline
                      ? null
                      : const SettingsSwitchLoading(),
                ),
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: RecoveryProtectionNotice(),
                ),
                if (!widget.bridge.enrolledClientApprovalAvailable)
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
      if (widget.sections.contains(RecoverySection.passkeys))
        card('Passkeys', const [
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: RedactedText('Passkey added 5 Nov 2026, 10:38'),
            subtitle: RedactedText('Last used 25 Nov 2026, 09:38'),
          ),
        ]),
      if (widget.sections.contains(RecoverySection.devices))
        (widget.devicesCard ??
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
    final s = status;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget._all && widget.sectionCard == null) ...[
          const Text(
            'Recovery',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
        ],
        if (busy && s == null && widget.sectionCard == null && !widget.offline)
          const LinearProgressIndicator(),
        // A load failure leads the panel: the notice and its retry sit
        // directly above the section they concern, never stranded below
        // every card. Offline there is no error to show at all - the
        // page-level status card already says why sections are disabled.
        if (failed && !widget.offline)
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
              offline: widget.offline,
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
                        onPressed: busy
                            ? null
                            : () => cancelRequest(s.request!),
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
      message: 'This device is set up to work offline',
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
