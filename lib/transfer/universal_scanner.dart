import '../otp_notice.dart';
import '../scanner_overlay.dart';
import '../sharing_invite_link.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../offline_totp/import_outcome.dart';
import 'migration_collection.dart';
import '../offline_totp/otp_account.dart'
    show OtpFormatError, OtpFormatException;
import '../otpauth.dart';
import '../phone_signin_qr.dart';
import '../qr_camera.dart';
import '../totp_enrollment.dart' show QrCameraBuilder;
import 'qr_import_detector.dart';
import 'scanner_presentation.dart';

/// What the scanner hands back. Exactly one of the two.
sealed class ScanOutcome {
  const ScanOutcome();
}

final class ScannedSharingInvite extends ScanOutcome {
  const ScannedSharingInvite(this.token);
  final String token;
  @override
  String toString() => 'ScannedSharingInvite(redacted)';
}

/// A normal single-account setup QR: continue the existing add-key form.
final class ScannedSingle extends ScanOutcome {
  const ScannedSingle(this.value);
  final OtpauthImport value;
}

/// A complete Google export (all parts scanned): continue to batch review.
final class ScannedMigration extends ScanOutcome {
  ScannedMigration(this.outcome);
  final ImportOutcome outcome;
  @override
  String toString() => 'ScannedMigration(redacted)';
}

String migrationErrorMessage(OtpFormatError e) => switch (e) {
  OtpFormatError.conflictingMetadata => 'This QR code is from a different export. Finish the current one first, or cancel and start again.',
  OtpFormatError.tooLarge => 'This export is too large to import.',
  OtpFormatError.unsupportedType =>
    'This export has a code type that is not supported.',
  _ => 'The QR code was scanned, but its contents are not a valid Google Authenticator export. Show the export again, or export again from the source app.',
};

/// The one scanner for adding keys. It reads the QR itself: a normal setup QR
/// completes at once; a Google export QR starts a collection that waits for
/// every part (any order, repeats ignored) before returning. Cancelling returns
/// null and nothing was saved.
class UniversalScannerPage extends StatelessWidget {
  const UniversalScannerPage({super.key, this.camera});

  /// Replaceable in tests.
  final QrCameraBuilder? camera;

  @override
  Widget build(BuildContext context) =>
      _UniversalScannerPanel(key: ObjectKey(camera), camera: camera);
}

class _UniversalScannerPanel extends StatefulWidget {
  const _UniversalScannerPanel({super.key, this.camera});
  final QrCameraBuilder? camera;

  @override
  State<_UniversalScannerPanel> createState() => _UniversalScannerState();
}

class _UniversalScannerState extends State<_UniversalScannerPanel> {
  final collection = MigrationCollection();
  final _providers = ProviderContainer();
  bool done = false;

  TransferScannerPresentation get _view =>
      _providers.read(transferScannerPresentation.notifier);
  bool get _cameraIsCurrent =>
      mounted &&
      !done &&
      (ModalRoute.of(context)?.isCurrent ?? true) &&
      _providers.read(transferScannerPresentation).problem == null;

  void onText(String text) {
    if (!_cameraIsCurrent) return;
    try {
      _onText(text);
    } catch (_) {
      _say('That QR code could not be processed. Try again.');
    }
  }

  void _complete(ScanOutcome result) {
    if (!_cameraIsCurrent) return;
    done = true;
    collection.clear();
    Navigator.of(context).pop<ScanOutcome>(result);
  }

  void _onText(String text) {
    if (PhoneSigninQr.belongsToFamily(text)) {
      _say(PhoneSigninQr.wrongScannerNotice);
      return;
    }
    switch (detectImportQr(text)) {
      case ImportQrKind.sharingInvite:
        final token = parseSharingInvite(text.trim());
        if (token != null) _complete(ScannedSharingInvite(token));
      case ImportQrKind.otpauthSingle:
        try {
          _complete(ScannedSingle(parseOtpauth(text.trim())));
        } on OtpauthException catch (e) {
          _say(e.message);
        }
      case ImportQrKind.googleMigration:
        try {
          collection.scan(text.trim());
          if (collection.complete) {
            _complete(ScannedMigration(collection.outcome()));
          } else if (_cameraIsCurrent) {
            _view.notice(
              ScannerStatus(
                OtpNoticeSeverity.success,
                'Scanned ${collection.collected} of ${collection.expected} Google export QR codes. Show the next one, in any order.',
              ),
            );
          }
        } on OtpFormatException catch (e) {
          _say(migrationErrorMessage(e.error));
        }
      case ImportQrKind.unknown:
        _say('That QR code is not an authenticator setup or export code.');
    }
  }

  void _say(String m) {
    final next = ScannerStatus(
      m == PhoneSigninQr.wrongScannerNotice
          ? OtpNoticeSeverity.warning
          : OtpNoticeSeverity.error,
      m,
    );
    if (_cameraIsCurrent) _view.notice(next);
  }

  @override
  void dispose() {
    collection.clear();
    _providers.dispose();
    super.dispose();
  }

  static const hint =
      'Point the camera at a setup QR code, or at a Google Authenticator export QR code. '
      'The image is read on this device only.';

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _buildScanner(ref.watch(transferScannerPresentation)),
    ),
  );

  Widget _buildScanner(TransferScannerView view) => Scaffold(
    appBar: AppBar(title: const Text('Scan QR code')),
    body: Stack(
      fit: StackFit.expand,
      children: [
        if (view.problem == null)
          (widget.camera ?? (t, e) => QrCameraView(onText: t, onError: e))(
            onText,
            (p) {
              if (_cameraIsCurrent) _view.cameraFailed(p);
            },
          )
        else
          Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                view.problem == QrCameraProblem.permissionDenied
                    ? 'Camera permission is off. Allow camera access in settings, or go back and enter the setup key by hand.'
                    : 'The camera is not available. Go back and enter the setup key by hand.',
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ScannerOverlay(instruction: hint, status: view.status),
      ],
    ),
  );
}
