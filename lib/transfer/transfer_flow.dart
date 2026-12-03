import '../content_width.dart';
import '../otp_notice.dart';

import 'package:material_ui/material_ui.dart';

import '../offline_totp/import_outcome.dart';
import '../offline_totp/otp_account.dart';
import '../offline_totp/otpauth_uri.dart';
import 'android_import_picker.dart'
    show ImportPickerError, ImportPickerException;
import 'import_formats.dart';
import 'import_review.dart';
import 'transfer_pages.dart';
import 'universal_scanner.dart';

/// Import-only shell-owned composition. The shell supplies owner-bound saver/source and retires this
/// widget when its verified session or local-unlock generation changes.
class TransferFlow extends StatefulWidget {
  const TransferFlow({
    super.key,
    required this.saver,
    this.existing = const {},
    this.readFile,
    this.onSaved,
    this.onReviewClosed,
    this.exportPage,
    this.onInvite,
  });
  final ImportSaver saver;
  final Future<void> Function(String)? onInvite;
  final Widget? exportPage;
  final Set<(String?, String)> existing;
  final Future<String?> Function()? readFile;
  final Future<void> Function()? onSaved;
  final Future<void> Function()? onReviewClosed;
  @override
  State<TransferFlow> createState() => _TransferFlowState();
}

class _TransferFlowState extends State<TransferFlow> {
  static const inviteHint = 'Open this sharing link in OTPanda to accept it.';
  String message = '';
  bool busy = false;
  Future<void> review(ImportOutcome outcome) async {
    if (!mounted) return;
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => ImportReviewPage(
          model: ImportReviewModel.fromOutcome(
            outcome,
            existing: widget.existing,
          ),
          saver: widget.saver,
        ),
      ),
    );
    try {
      if (saved == true) await widget.onSaved?.call();
    } catch (_) {
      if (mounted) {
        setState(
          () => message =
              'Import saved, but the accounts list could not refresh.',
        );
      }
    } finally {
      await widget.onReviewClosed?.call();
    }
  }

  Future<void> scan() async {
    final result = await Navigator.of(context).push<ScanOutcome>(
      MaterialPageRoute(builder: (_) => const UniversalScannerPage()),
    );
    if (!mounted || result == null) return;
    switch (result) {
      case ScannedSharingInvite(:final token):
        if (widget.onInvite != null) {
          await widget.onInvite!(token);
        } else if (mounted) {
          setState(() => message = inviteHint);
        }
      case ScannedMigration(:final outcome):
        await review(outcome);
      case ScannedSingle(:final value):
        try {
          await review(ImportOutcome([parseOtpauthUri(value.uri)], const []));
        } on OtpFormatException {
          if (mounted) {
            setState(() => message = 'That setup code could not be imported.');
          }
        }
    }
  }

  Future<void> file() async {
    if (busy || widget.readFile == null) return;
    setState(() => busy = true);
    try {
      final text = await widget.readFile!();
      if (text != null && mounted) await review(parseImportFile(text));
    } on OtpFormatException catch (e) {
      if (mounted) {
        setState(
          () => message = e.error == OtpFormatError.encrypted
              ? 'Password-protected files are not supported yet.'
              : 'That file could not be imported. Nothing was saved.',
        );
      }
    } on ImportPickerException catch (e) {
      if (mounted && e.error == ImportPickerError.unavailable) {
        setState(
          () => message = 'Opening files is not available in this app yet. Nothing was saved.',
        );
      } else if (mounted) {
        setState(() => message = 'Could not open the file. Nothing was saved.');
      }
    } catch (_) {
      if (mounted) {
        setState(() => message = 'Could not open the file. Nothing was saved.');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      if (message.isNotEmpty)
        ContentWidth(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: OtpNotice(
              message: message,
              severity: message == inviteHint
                  ? OtpNoticeSeverity.info
                  : OtpNoticeSeverity.error,
              dismiss: OtpNoticeDismiss.persistent,
            ),
          ),
        ),
      Expanded(
        child: TransferCodesPage(
          onScanImport: scan,
          onExport: widget.exportPage == null
              ? null
              : () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => widget.exportPage!),
                ),
          onImportFile: widget.readFile == null ? null : file,
        ),
      ),
    ],
  );
}
