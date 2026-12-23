import 'otp_notice.dart';
import 'sharing_invite_link.dart';

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'codes/generated_dialog_presentation.dart';
import 'codes/enrollment_form_presentation.dart';
import 'codes/enrollment_capture_presentation.dart';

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

class TotpEntryDialog extends StatelessWidget {
  final BrowserSessionBridge bridge;
  final String entryId;
  final bool Function()? identityAlive;
  final void Function() Function(void Function())? observeRetirement;

  const TotpEntryDialog({
    super.key,
    required this.bridge,
    required this.entryId,
    this.identityAlive,
    this.observeRetirement,
  });

  @override
  Widget build(BuildContext context) => KeyedSubtree(
    key: ObjectKey(bridge),
    child: _TotpEntryPanel(key: ValueKey(entryId), dialog: this),
  );
}

class _TotpEntryPanel extends StatefulWidget {
  final TotpEntryDialog dialog;
  const _TotpEntryPanel({super.key, required this.dialog});

  @override
  State<_TotpEntryPanel> createState() => _TotpEntryPanelState();
}

class _TotpEntryPanelState extends State<_TotpEntryPanel>
    with WidgetsBindingObserver {
  final _presentation = ProviderContainer();
  GeneratedDialogPresentation get _view =>
      _presentation.read(generatedDialogPresentation.notifier);
  bool paused = false;
  bool retired = false;
  int _request = 0;
  void Function()? _stopObserving;
  bool get _active =>
      mounted && !retired && (widget.dialog.identityAlive?.call() ?? true);

  void _clear() {
    ++_request;
    loading = false;
    retryAt = 0;
    store.clear();
  }

  void _retire() {
    retired = true;
    timer?.cancel();
    _clear();
    // The source may be retiring during its widget tree's build or disposal.
    scheduleMicrotask(() {
      if (mounted) _view.show();
    });
  }

  bool _backgrounded(AppLifecycleState? state) =>
      state == AppLifecycleState.hidden ||
      state == AppLifecycleState.paused ||
      state == AppLifecycleState.detached;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    paused = _backgrounded(state);
    if (paused) {
      _clear();
      _view.show();
    } else if (state == AppLifecycleState.resumed) {
      retryAt = 0;
      load();
    }
  }

  final watch = Stopwatch()..start();
  late final store = TotpReadStore(
    _TotpTransport(widget.dialog.bridge, widget.dialog.entryId),
    monotonicMilliseconds: () => watch.elapsedMilliseconds,
  );
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopObserving?.call();
    timer?.cancel();
    _clear();
    _presentation.dispose();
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
    paused = _backgrounded(WidgetsBinding.instance.lifecycleState);
    WidgetsBinding.instance.addObserver(this);
    _stopObserving = widget.dialog.observeRetirement?.call(_retire);
    WidgetsBinding.instance.addPostFrameCallback((_) => load());
    timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || paused) return;
      if (_active &&
          store.remainingSeconds() == 0 &&
          DateTime.now().millisecondsSinceEpoch >= retryAt) {
        load();
      }
      _publish();
    });
  }

  void _publish() {
    if (!_active || paused) {
      _view.show();
      return;
    }
    final seconds = store.remainingSeconds();
    final code = seconds > 0 ? store.visible()?.value : null;
    _view.show(code: code, seconds: seconds, error: error);
  }

  Future<void> load() async {
    if (!_active || paused || loading) return;
    final request = ++_request;
    loading = true;
    try {
      await store.load(widget.dialog.entryId);
      if (request == _request && _active) error = '';
    } catch (_) {
      if (request == _request && _active) {
        error = 'Waiting for your connection. Retrying automatically.';
      }
    } finally {
      if (request == _request && _active) {
        retryAt = DateTime.now().millisecondsSinceEpoch + 5000;
        loading = false;
        _publish();
      }
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _presentation,
    child: Consumer(
      builder: (context, ref, _) =>
          _buildDialog(context, ref.watch(generatedDialogPresentation)),
    ),
  );

  Widget _buildDialog(BuildContext context, GeneratedDialogView view) {
    final code = _active && !paused ? view.code : null, left = view.seconds;
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 520),
      title: const Text('Authenticator code'),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              code ?? '------',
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
            if (view.error.isNotEmpty)
              OtpNotice(message: view.error, dismiss: OtpNoticeDismiss.manual),
            IconButton(
              tooltip: 'Copy code',
              onPressed: code == null
                  ? null
                  : () async {
                      final current = _active && !paused
                          ? store.visible()
                          : null;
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

  final _formContainer = ProviderContainer();
  EnrollmentFormPresentation get _form =>
      _formContainer.read(enrollmentFormPresentation.notifier);
  EnrollmentFormView get _formValue =>
      _formContainer.read(enrollmentFormPresentation);

  EnrollmentCapturePresentation get _capture =>
      _formContainer.read(enrollmentCapturePresentation.notifier);
  EnrollmentCaptureView get _captureValue =>
      _formContainer.read(enrollmentCapturePresentation);
  Object _cameraGeneration = Object();
  Timer? _progressTimer;

  @override
  void dispose() {
    _progressTimer?.cancel();
    _identityWatch?.cancel();
    migration.clear();
    found = null;
    _formContainer.dispose();
    key.clear();
    label.dispose();
    account.dispose();
    key.dispose();
    super.dispose();
  }

  void advance(OtpauthImport v) {
    if (found != null || !mounted || !_checkIdentity()) return;
    key.clear();
    found = v;
    label.text = v.name;
    account.text = v.account;
    _form.review(v.issuer);
  }

  final migration = MigrationCollection();
  bool collectingReview = false;
  Timer? _identityWatch;
  ImportSaver? _pinned;

  @override
  void initState() {
    super.initState();
    _loadDirectory();
    if (widget.importSaverNow != null || widget.identityAlive != null) {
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
    final alive = widget.identityAlive?.call() ?? true;
    if (live == null) {
      if (!alive) _lose();
      return alive;
    }
    final now = live();
    if (_pinned == null && now != null) _pinned = now;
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
    found = null;
    _cameraGeneration = Object();
    _progressTimer?.cancel();
    _capture.reset();
    _form.reset();
    final nav = Navigator.of(context);
    if (r != null && r.isActive) nav.removeRoute(r);
    if (mounted) nav.pop();
  }

  ImportSaver? _currentSaver() {
    final live = widget.importSaverNow;
    if (live == null) return widget.importSaver;
    return _checkIdentity() ? live() : null;
  }

  bool _cameraActive(Object generation) =>
      mounted &&
      !_lost &&
      found == null &&
      !collectingReview &&
      identical(generation, _cameraGeneration) &&
      !_captureValue.manual &&
      _captureValue.problem == null &&
      _checkIdentity();

  void onScan(String text, Object generation) {
    if (!_cameraActive(generation)) return;
    try {
      _onScan(text);
    } catch (_) {
      // A handler error must be visible, never a scanner that just sits there.
      if (mounted && !_lost) {
        _capture.notice('That QR code could not be processed. Try again.');
      }
    }
  }

  void _onScan(String text) {
    if (PhoneSigninQr.belongsToFamily(text)) {
      _capture.notice(PhoneSigninQr.wrongScannerNotice);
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
    final kind = detectImportQr(text);
    if (migration.collected > 0 && kind != ImportQrKind.googleMigration) {
      _capture.notice(
        'Finish scanning this Google export, or cancel and start again.',
      );
      return;
    }
    if (kind == ImportQrKind.googleMigration) {
      final saver = _currentSaver();
      if (saver == null) {
        if (!_lost) {
          _capture.notice(
            'Google export import is not ready yet. Keep the code in view for a few seconds. If this stays, close this and reopen the app.',
          );
        }
        return;
      }
      try {
        migration.scan(text);
        if (!migration.complete) {
          final message =
              'Scanned ${migration.collected} of ${migration.expected} Google export QR codes. Show the next one, in any order.';
          _capture.notice(message, progress: true);
          _progressTimer?.cancel();
          _progressTimer = Timer(const Duration(seconds: 4), () {
            if (mounted && !_lost) _capture.clearProgress(message);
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
          if (mounted && !_lost && _checkIdentity()) {
            if (saved == true) {
              Navigator.of(context).pop<String>('');
            } else {
              _capture.notice(
                'Import review closed. If a save was started, open Transfer codes to check its result.',
              );
            }
          }
        });
      } on OtpFormatException {
        _capture.notice(
          'The QR code was scanned, but it is not a valid part of this Google export. Show the export again, or cancel and start again.',
        );
      }
      return;
    }
    try {
      advance(parseOtpauth(text));
    } on OtpauthException catch (e) {
      if (mounted && !_lost) _capture.notice(e.message);
    }
  }

  void onProblem(QrCameraProblem problem, Object generation) {
    if (!_cameraActive(generation)) return;
    // The old camera can keep a queued callback after it has gone offstage.
    _cameraGeneration = Object();
    if (problem == QrCameraProblem.unavailable) key.clear();
    _capture.cameraProblem(problem);
  }

  void _nextFromManual() {
    if (!mounted || !_checkIdentity() || !_captureValue.manual) return;
    final v = parseSetupKey(key.text);
    if (v != null) advance(v);
  }

  Future<void> save() async {
    final v = found;
    if (!mounted || _formValue.busy || v == null || !_checkIdentity()) return;
    final name = label.text.trim();
    if (name.isEmpty) {
      _form.nameRequired();
      return;
    }
    final login = account.text.trim();
    final service = _formValue.chosen?.id;
    if (!_form.beginSave()) return;
    try {
      final id = await widget.bridge.addTotp(
        name,
        login,
        v.uri,
        catalogId: service,
      );
      if (mounted && _checkIdentity()) Navigator.pop(context, id);
    } catch (_) {
      if (mounted && _checkIdentity()) _form.saveFailed();
    }
    // A successful reply closes this route, so keep its actions locked until
    // disposal. A refusal unlocks only the still-current form.
  }

  Widget stageOne(EnrollmentCaptureView view) {
    final generation = _cameraGeneration;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!view.manual)
          // The preview fills the panel width and stays at least square so a
          // QR code is easy to frame (#418).
          AspectRatio(
            aspectRatio: 1,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: view.problem == null
                  ? widget.camera(
                      (text) => onScan(text, generation),
                      (problem) => onProblem(problem, generation),
                    )
                  : Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(16),
                        child: OtpNotice(
                          key: const Key('camera-problem'),
                          message:
                              view.problem == QrCameraProblem.permissionDenied
                              ? 'Camera permission is off. Allow camera access in settings, or enter the key manually.'
                              : 'The camera is not available. Enter the key manually.',
                          severity:
                              view.problem == QrCameraProblem.permissionDenied
                              ? OtpNoticeSeverity.warning
                              : OtpNoticeSeverity.error,
                          dismiss: OtpNoticeDismiss.manual,
                        ),
                      ),
                    ),
            ),
          )
        else ...[
          if (view.noCamera)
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
            obscureText: !view.showKey,
            autocorrect: false,
            enableSuggestions: false,
            maxLength: 2048,
            onChanged: (text) {
              if (mounted && !_lost && _captureValue.manual) {
                _capture.keyValidity(parseSetupKey(text) != null);
              }
            },
            decoration: InputDecoration(
              labelText: 'Setup key',
              helperText: 'Key from the service, or an otpauth link',
              suffixIcon: IconButton(
                tooltip: view.showKey ? 'Hide key' : 'Show key',
                icon: Icon(
                  view.showKey ? Icons.visibility_off : Icons.visibility,
                ),
                onPressed: () {
                  if (mounted && _checkIdentity() && _captureValue.manual) {
                    _capture.toggleKeyVisibility();
                  }
                },
              ),
            ),
            onSubmitted: (_) => _nextFromManual(),
          ),
        ],
        if (!view.manual && view.notice.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: OtpNotice(
              message: view.notice,
              // A sign-in code in this scanner is the user's own QR, not a
              // failure: show it as a warning, never as an error.
              severity: view.noticeIsProgress
                  ? OtpNoticeSeverity.success
                  : view.notice == PhoneSigninQr.wrongScannerNotice
                  ? OtpNoticeSeverity.warning
                  : OtpNoticeSeverity.error,
              dismiss: OtpNoticeDismiss.manual,
            ),
          ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: () {
            if (!_checkIdentity()) return;
            _cameraGeneration = Object();
            _progressTimer?.cancel();
            key.clear();
            _capture.toggleMode();
          },
          child: Text(view.manual ? 'Scan QR code' : 'Enter key manually'),
        ),
        if (view.manual) ...[
          const SizedBox(height: 4),
          FilledButton(
            onPressed: view.keyValid ? _nextFromManual : null,
            child: const Text('Next'),
          ),
        ],
      ],
    );
  }

  ServiceDirectory get _directory =>
      widget.directory ?? ServiceDirectory.instance;

  /// Matches shown under the display name while no service is chosen.
  bool _directoryReady = false;

  void _loadDirectory() {
    if (_directoryReady) return;
    _directory.ensureReady().then((_) {
      if (!mounted || _lost) return;
      _directoryReady = true;
      _suggest(label.text);
    }, onError: (Object _) {});
  }

  /// Autofill-style suggestions from what the user types. None while a
  /// service is chosen, and none until two characters are typed.
  void _suggest(String text) {
    final q = text.trim();
    if (!mounted || _lost) return;
    final next = _formValue.chosen != null || !_directoryReady || q.length < 2
        ? const <PublicService>[]
        : PublicServiceCatalog.fromDirectory(
            _directory.services,
            _directory.fetchedAtMs,
          ).search(q).take(5).toList(growable: false);
    _form.suggest(next);
  }

  void _choose(PublicService selected) {
    if (!mounted || _formValue.busy || !_checkIdentity()) return;
    label.text = selected.name;
    _form.choose(selected);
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

  Widget chosenService(EnrollmentFormView view) => _serviceTile(
    view.chosen!,
    key: const Key('chosen-service'),
    trailing: IconButton(
      key: const Key('remove-service'),
      tooltip: 'Remove service',
      icon: const Icon(Icons.close),
      onPressed: view.busy
          ? null
          : () {
              if (mounted && !_formValue.busy && _checkIdentity()) {
                _form.choose(null);
              }
            },
    ),
  );

  Widget suggestionList(EnrollmentFormView view) => Column(
    key: const Key('service-suggestions'),
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final s in view.suggestions)
        InkWell(
          key: Key('suggest-${s.id}'),
          onTap: view.busy ? null : () => _choose(s),
          child: _serviceTile(s),
        ),
    ],
  );

  Widget stageTwo(EnrollmentFormView view) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text(
        'The key is encrypted in your cloud account so OTPanda can generate codes.',
      ),
      const SizedBox(height: 8),
      if (view.issuer != null) Text('Issuer: ${view.issuer}'),
      TextField(
        controller: label,
        maxLength: 120,
        enabled: !view.busy,
        decoration: const InputDecoration(labelText: 'Display name'),
        onChanged: _suggest,
      ),
      if (view.chosen != null) chosenService(view),
      if (view.suggestions.isNotEmpty) suggestionList(view),
      TextField(
        controller: account,
        maxLength: 120,
        enabled: !view.busy,
        decoration: const InputDecoration(labelText: 'Account (optional)'),
      ),
      if (view.error.isNotEmpty)
        OtpNotice(message: view.error, dismiss: OtpNoticeDismiss.manual),
      if (view.busy) const LinearProgressIndicator(),
    ],
  );

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _formContainer,
    child: Consumer(
      builder: (context, ref, _) {
        final form = ref.watch(enrollmentFormPresentation);
        return _buildForm(
          context,
          form,
          form.ready ? null : ref.watch(enrollmentCapturePresentation),
        );
      },
    ),
  );

  Widget _buildForm(
    BuildContext context,
    EnrollmentFormView view,
    EnrollmentCaptureView? capture,
  ) => PopScope(
    // No dismissal (outside tap, back, route pop) while saving or verifying:
    // a finished add must always return its entry id so the shell can refresh.
    canPop: !view.busy,
    child: AdaptivePanel(
      title: 'Add authenticator',
      onClose: view.busy ? null : () => Navigator.pop(context),
      actions: [
        TextButton(
          onPressed: view.busy ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        if (view.ready)
          FilledButton(
            onPressed: view.busy ? null : save,
            child: const Text('Add'),
          ),
      ],
      child: view.ready ? stageTwo(view) : stageOne(capture!),
    ),
  );
}
