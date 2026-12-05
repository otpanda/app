import 'otp_notice.dart';
import 'sharing_invite_link.dart';

import 'dart:async';

import 'transfer/import_review.dart';
import 'transfer/migration_collection.dart';
import 'transfer/qr_import_detector.dart';
import 'transfer/transfer_pages.dart';
import 'offline_totp/otp_account.dart';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'adaptive_panel.dart';
import 'app_theme.dart';

import 'browser_session_contract.dart';
import 'otpauth.dart';
import 'public_service_catalog.dart';
import 'service_directory.dart';
import 'service_logo.dart';
import 'phone_signin_qr.dart';
import 'qr_camera.dart';
import 'session_contract.dart';
import 'totp_read_contract.dart';

class _TotpTransport implements SessionTransport {
  final BrowserSessionBridge bridge;
  final String entry;
  const _TotpTransport(this.bridge, this.entry);
  @override
  Future<SessionResponse> getManagement(String path) =>
      path == '/v1/manage/session'
      ? bridge.read(path)
      : (bridge as TotpManagementBridge).totpCode(entry);
  @override
  Future<void> close() async {}
}

class TotpEntryDialog extends StatefulWidget {
  final BrowserSessionBridge bridge;
  final String entryId;
  const TotpEntryDialog({
    super.key,
    required this.bridge,
    required this.entryId,
  });
  @override
  State<TotpEntryDialog> createState() => _TotpEntryDialogState();
}

class _TotpEntryDialogState extends State<TotpEntryDialog>
    with WidgetsBindingObserver {
  bool paused = false;
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    paused =
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached;
    if (paused) {
      store.clear();
    } else if (state == AppLifecycleState.resumed) {
      retryAt = 0;
      load();
    }
    if (mounted) setState(() {});
  }

  final watch = Stopwatch()..start();
  late final store = TotpReadStore(
    _TotpTransport(widget.bridge, widget.entryId),
    monotonicMilliseconds: () => watch.elapsedMilliseconds,
  );
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    timer?.cancel();
    store.clear();
    watch.stop();
    super.dispose();
  }

  Timer? timer;
  bool loading = false;
  int retryAt = 0;
  String error = '';
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => load());
    timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || paused) return;
      if (store.remainingSeconds() == 0 &&
          DateTime.now().millisecondsSinceEpoch >= retryAt) {
        load();
      }
      setState(() {});
    });
  }

  Future<void> load() async {
    if (loading || paused) return;
    loading = true;
    try {
      await store.load(widget.entryId);
      error = '';
    } catch (_) {
      error = 'Waiting for your connection. Retrying automatically.';
    } finally {
      retryAt = DateTime.now().millisecondsSinceEpoch + 5000;
      loading = false;
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final code = store.visible(), left = store.remainingSeconds();
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 520),
      title: const Text('Authenticator code'),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              code?.value ?? '------',
              style: const TextStyle(
                fontSize: 36,
                fontFamily: 'Figtree',
                fontWeight: FontWeight.w700,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
            Text(
              code == null
                  ? 'Checking automatically...'
                  : 'Expires in $left seconds',
            ),
            if (error.isNotEmpty)
              OtpNotice(message: error, dismiss: OtpNoticeDismiss.manual),
            IconButton(
              tooltip: 'Copy code',
              onPressed: code == null
                  ? null
                  : () async {
                      final current = store.visible();
                      if (current != null) {
                        await Clipboard.setData(
                          ClipboardData(text: current.value),
                        );
                      }
                    },
              icon: const Icon(Icons.copy),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Done'),
        ),
      ],
    );
  }
}

typedef QrCameraBuilder = Widget Function(
  void Function(String text) onText,
  void Function(QrCameraProblem problem) onError,
);

Widget _defaultCamera(
  void Function(String text) onText,
  void Function(QrCameraProblem problem) onError,
) => QrCameraView(onText: onText, onError: onError);

/// Two stages. 1: camera opens at once (or a key field after the toggle) and
/// the first valid key advances. 2: name and account, prefilled from the key.
Future<String?> addTotpDialog(
  BuildContext context,
  TotpManagementBridge bridge, {
  QrCameraBuilder camera = _defaultCamera,
  ServiceDirectory? directory,
  ImportSaver? importSaver,

  /// Looked up at each scan, so a saver that becomes available after the dialog
  /// opened (the web session identity read can finish late) is used by the
  /// next frame without reopening. Ownership checks stay inside the saver.
  ImportSaver? Function()? importSaverNow,

  /// False once the identity that opened this dialog is gone (shell disposed
  /// by sign-out or owner switch). With importSaverNow it ends the dialog and
  /// everything it holds, including a visible review or entry form.
  bool Function()? identityAlive,
  Set<(String?, String)> existingImports = const {},
}) async => showAdaptivePanel<String>(
  context: context,
  builder: (_) => _AddTotp(
    bridge: bridge,
    camera: camera,
    directory: directory,
    importSaver: importSaver,
    importSaverNow: importSaverNow,
    identityAlive: identityAlive,
    existingImports: existingImports,
  ),
);

class _AddTotp extends StatefulWidget {
  final TotpManagementBridge bridge;
  final QrCameraBuilder camera;
  final ServiceDirectory? directory;
  final ImportSaver? importSaver;
  final ImportSaver? Function()? importSaverNow;
  final bool Function()? identityAlive;
  final Set<(String?, String)> existingImports;
  const _AddTotp({
    required this.bridge,
    required this.camera,
    this.directory,
    this.importSaver,
    this.importSaverNow,
    this.identityAlive,
    this.existingImports = const {},
  });
  @override
  State<_AddTotp> createState() => _AddTotpState();
}

class _AddTotpState extends State<_AddTotp> {
  final label = TextEditingController(),
      account = TextEditingController(),
      key = TextEditingController();
  OtpauthImport? found;

  /// The catalogue service the user chose. Kept until the user removes or
  /// replaces it: editing the name never rebinds or drops it.
  PublicService? chosen;
  bool manual = false, busy = false, showKey = false, noCamera = false;
  QrCameraProblem? problem;
  String scanError = '', error = '';
  String _progress = '';
  Timer? _progressTimer;

  @override
  void dispose() {
    _progressTimer?.cancel();
    _identityWatch?.cancel();
    migration.clear();
    key.clear();
    label.dispose();
    account.dispose();
    key.dispose();
    super.dispose();
  }

  void advance(OtpauthImport v) {
    if (found != null || !mounted) return;
    key.clear();
    setState(() {
      found = v;
      label.text = v.name;
      account.text = v.account;
      error = '';
    });
  }

  final migration = MigrationCollection();
  bool collectingReview = false;
  Timer? _identityWatch;
  ImportSaver? _pinned;

  @override
  void initState() {
    super.initState();
    _loadDirectory();
    if (widget.importSaverNow != null) {
      _identityWatch = Timer.periodic(
        const Duration(seconds: 1),
        (_) => _checkIdentity(),
      );
    }
  }

  Route<bool>? _reviewRoute;
  bool _lost = false;

  /// With a live lookup the captured saver is never a fallback: null from the
  /// lookup means "not ready" before any saver was seen and "identity ended"
  /// after one was. The first saver seen is pinned. A different saver, a later
  /// null, or identityAlive() == false is a sign-out or owner switch.
  bool _checkIdentity() {
    if (_lost) return false;
    final live = widget.importSaverNow;
    if (live == null) return true;
    final now = live();
    if (_pinned == null && now != null) _pinned = now;
    final alive = widget.identityAlive?.call() ?? true;
    if (alive && (_pinned == null || identical(_pinned, now))) return true;
    _lose();
    return false;
  }

  /// Identity ended: end every stage that can hold data. The collected export
  /// parts, the entered key and name, the visible review route (its model goes
  /// with it, nothing is saved) and the dialog itself.
  void _lose() {
    _lost = true;
    _identityWatch?.cancel();
    migration.clear();
    key.clear();
    label.clear();
    account.clear();
    final r = _reviewRoute;
    _reviewRoute = null;
    if (!mounted) return;
    setState(() {
      found = null;
      scanError = '';
      error = '';
    });
    final nav = Navigator.of(context);
    if (r != null && r.isActive) nav.removeRoute(r);
    if (mounted) nav.pop();
  }

  ImportSaver? _currentSaver() {
    final live = widget.importSaverNow;
    if (live == null) return widget.importSaver;
    return _checkIdentity() ? live() : null;
  }

  void onScan(String text) {
    if (_lost) return;
    try {
      _onScan(text);
    } catch (_) {
      // A handler error must be visible, never a scanner that just sits there.
      const m = 'That QR code could not be processed. Try again.';
      if (mounted && scanError != m) setState(() => scanError = m);
    }
  }

  void _onScan(String text) {
    if (found != null || collectingReview) return;
    if (PhoneSigninQr.belongsToFamily(text)) {
      if (mounted && scanError != PhoneSigninQr.wrongScannerNotice) {
        setState(() => scanError = PhoneSigninQr.wrongScannerNotice);
      }
      return;
    }
    final invite = parseSharingInvite(text.trim());
    if (invite != null && widget.bridge is SharingInviteBridge) {
      final accepted = (widget.bridge as SharingInviteBridge).openInvite(
        invite,
      );
      if (accepted && mounted) Navigator.of(context).pop();
      return;
    }
    if (migration.collected > 0 &&
        detectImportQr(text) != ImportQrKind.googleMigration) {
      setState(
        () => scanError =
            'Finish scanning this Google export, or cancel and start again.',
      );
      return;
    }
    if (detectImportQr(text) == ImportQrKind.googleMigration) {
      final saver = _currentSaver();
      if (saver == null) {
        setState(
          () => scanError = 'Google export import is not ready yet. Keep the code in view for a few seconds. If this stays, close this and reopen the app.',
        );
        return;
      }
      try {
        migration.scan(text);
        if (!migration.complete) {
          final m =
              'Scanned ${migration.collected} of ${migration.expected} Google export QR codes. Show the next one, in any order.';
          setState(() {
            scanError = m;
            _progress = m;
          });
          _progressTimer?.cancel();
          _progressTimer = Timer(const Duration(seconds: 4), () {
            if (mounted && scanError == m) setState(() => scanError = '');
          });
          return;
        }
        final outcome = migration.outcome();
        migration.clear();
        collectingReview = true;
        final route = MaterialPageRoute<bool>(
          builder: (_) => ImportReviewPage(
            model: ImportReviewModel.fromOutcome(
              outcome,
              existing: widget.existingImports,
            ),
            saver: saver,
          ),
        );
        _reviewRoute = route;
        Navigator.of(context).push<bool>(route).then((saved) {
          collectingReview = false;
          _reviewRoute = null;
          if (mounted && !_lost) {
            if (saved == true) {
              Navigator.of(context).pop<String>('');
            } else {
              setState(
                () => scanError = 'Import review closed. If a save was started, open Transfer codes to check its result.',
              );
            }
          }
        });
      } on OtpFormatException {
        setState(
          () => scanError = 'The QR code was scanned, but it is not a valid part of this Google export. Show the export again, or cancel and start again.',
        );
      }
      return;
    }
    try {
      advance(parseOtpauth(text));
    } on OtpauthException catch (e) {
      if (mounted && scanError != e.message) {
        setState(() => scanError = e.message);
      }
    }
  }

  void onProblem(QrCameraProblem p) {
    if (!mounted) return;
    setState(() {
      problem = p;
      // No camera at all (a desktop without one): go straight to manual
      // entry. The button still offers the camera again. A denied permission
      // keeps its own explanation, since the user can fix that.
      if (p == QrCameraProblem.unavailable && found == null) {
        manual = true;
        noCamera = true;
        showKey = false;
        scanError = '';
        key.clear();
      }
    });
  }

  Future<void> save() async {
    final v = found;
    if (busy || v == null || !_checkIdentity()) return;
    if (label.text.trim().isEmpty) {
      setState(() => error = 'Enter a name.');
      return;
    }
    setState(() {
      busy = true;
      error = '';
    });
    try {
      final id = await widget.bridge.addTotp(
        label.text.trim(),
        account.text.trim(),
        v.uri,
        catalogId: chosen?.id,
      );
      if (mounted) Navigator.pop(context, id);
    } catch (_) {
      if (mounted) {
        setState(
          () => error =
              'Could not add authenticator. Check the key and try again.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget stageOne() {
    final valid = parseSetupKey(key.text) != null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!manual)
          // The preview fills the panel width and stays at least square so a
          // QR code is easy to frame (#418).
          AspectRatio(
            aspectRatio: 1,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: problem == null
                  ? widget.camera(onScan, onProblem)
                  : Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(16),
                        child: OtpNotice(
                          key: const Key('camera-problem'),
                          message: problem == QrCameraProblem.permissionDenied
                              ? 'Camera permission is off. Allow camera access in settings, or enter the key manually.'
                              : 'The camera is not available. Enter the key manually.',
                          severity: problem == QrCameraProblem.permissionDenied
                              ? OtpNoticeSeverity.warning
                              : OtpNoticeSeverity.error,
                          dismiss: OtpNoticeDismiss.manual,
                        ),
                      ),
                    ),
            ),
          )
        else ...[
          if (noCamera)
            const Padding(
              padding: EdgeInsets.only(bottom: 8),
              child: OtpNotice(
                key: Key('no-camera-note'),
                message: 'No camera found. Enter the key manually.',
                severity: OtpNoticeSeverity.info,
                dismiss: OtpNoticeDismiss.manual,
              ),
            ),
          TextField(
            controller: key,
            autofocus: true,
            obscureText: !showKey,
            autocorrect: false,
            enableSuggestions: false,
            maxLength: 2048,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: 'Setup key',
              helperText: 'Key from the service, or an otpauth link',
              suffixIcon: IconButton(
                tooltip: showKey ? 'Hide key' : 'Show key',
                icon: Icon(showKey ? Icons.visibility_off : Icons.visibility),
                onPressed: () => setState(() => showKey = !showKey),
              ),
            ),
            onSubmitted: (_) {
              final v = parseSetupKey(key.text);
              if (v != null) advance(v);
            },
          ),
        ],
        if (!manual && scanError.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: OtpNotice(
              message: scanError,
              // A sign-in code in this scanner is the user's own QR, not a
              // failure: show it as a warning, never as an error.
              severity: scanError == _progress && _progress.isNotEmpty
                  ? OtpNoticeSeverity.success
                  : scanError == PhoneSigninQr.wrongScannerNotice
                  ? OtpNoticeSeverity.warning
                  : OtpNoticeSeverity.error,
              dismiss: OtpNoticeDismiss.manual,
            ),
          ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: () => setState(() {
            manual = !manual;
            noCamera = false;
            problem = null;
            scanError = '';
            showKey = false;
            key.clear();
          }),
          child: Text(manual ? 'Scan QR code' : 'Enter key manually'),
        ),
        if (manual) ...[
          const SizedBox(height: 4),
          FilledButton(
            onPressed: valid
                ? () {
                    final v = parseSetupKey(key.text);
                    if (v != null) advance(v);
                  }
                : null,
            child: const Text('Next'),
          ),
        ],
      ],
    );
  }

  ServiceDirectory get _directory =>
      widget.directory ?? ServiceDirectory.instance;

  /// Matches shown under the display name while no service is chosen.
  List<PublicService> suggestions = const [];
  bool _directoryReady = false;

  void _loadDirectory() {
    if (_directoryReady) return;
    _directory.ensureReady().then((_) {
      if (!mounted) return;
      _directoryReady = true;
      _suggest(label.text);
    }, onError: (Object _) {});
  }

  /// Autofill-style suggestions from what the user types. None while a
  /// service is chosen, and none until two characters are typed.
  void _suggest(String text) {
    final q = text.trim();
    final next = chosen != null || !_directoryReady || q.length < 2
        ? const <PublicService>[]
        : PublicServiceCatalog.fromDirectory(
            _directory.services,
            _directory.fetchedAtMs,
          ).search(q).take(5).toList(growable: false);
    if (mounted) setState(() => suggestions = next);
  }

  void _choose(PublicService selected) {
    setState(() {
      chosen = selected;
      label.text = selected.name;
      suggestions = const [];
    });
  }

  Widget _serviceTile(PublicService s, {Widget? trailing, Key? key}) =>
      ListTile(
        key: key,
        contentPadding: EdgeInsets.zero,
        leading: ServiceAvatar(
          service: s.name,
          serviceId: s.id,
          color: context.pal.avatars.first,
          ink: context.pal.avatarInk,
          directory: widget.directory,
        ),
        title: Text(s.name),
        subtitle: Text(s.host),
        trailing: trailing,
      );

  Widget chosenService() => _serviceTile(
    chosen!,
    key: const Key('chosen-service'),
    trailing: IconButton(
      key: const Key('remove-service'),
      tooltip: 'Remove service',
      icon: const Icon(Icons.close),
      onPressed: busy
          ? null
          : () => setState(() {
              chosen = null;
              suggestions = const [];
            }),
    ),
  );

  Widget suggestionList() => Column(
    key: const Key('service-suggestions'),
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final s in suggestions)
        InkWell(
          key: Key('suggest-${s.id}'),
          onTap: busy ? null : () => _choose(s),
          child: _serviceTile(s),
        ),
    ],
  );

  Widget stageTwo() => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text(
        'The key is encrypted in your cloud account so OTPanda can generate codes.',
      ),
      const SizedBox(height: 8),
      if (found?.issuer != null) Text('Issuer: ${found!.issuer}'),
      TextField(
        controller: label,
        maxLength: 120,
        enabled: !busy,
        decoration: const InputDecoration(labelText: 'Display name'),
        onChanged: _suggest,
      ),
      if (chosen != null) chosenService(),
      if (suggestions.isNotEmpty) suggestionList(),
      TextField(
        controller: account,
        maxLength: 120,
        enabled: !busy,
        decoration: const InputDecoration(labelText: 'Account (optional)'),
      ),
      if (error.isNotEmpty)
        OtpNotice(message: error, dismiss: OtpNoticeDismiss.manual),
      if (busy) const LinearProgressIndicator(),
    ],
  );

  @override
  Widget build(BuildContext context) => PopScope(
    // No dismissal (outside tap, back, route pop) while saving or verifying:
    // a finished add must always return its entry id so the shell can refresh.
    canPop: !busy,
    child: AdaptivePanel(
      title: 'Add authenticator',
      onClose: busy ? null : () => Navigator.pop(context),
      actions: [
        TextButton(
          onPressed: busy ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        if (found != null)
          FilledButton(onPressed: busy ? null : save, child: const Text('Add')),
      ],
      child: found == null ? stageOne() : stageTwo(),
    ),
  );
}
