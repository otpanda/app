import '../otp_notice.dart';

import 'package:material_ui/material_ui.dart';
import '../content_width.dart';

import '../app_theme.dart';
import '../offline_totp/import_outcome.dart';
import '../offline_totp/otp_account.dart';
import 'import_review.dart';

/// Settings route for the section. Composition (hub entry, router allow-list)
/// belongs to the shell owner.
const settingsTransferRoute = 'settings/transfer-codes';

Widget _card(BuildContext context, String title, List<Widget> children) => Card(
  child: Padding(
    padding: const EdgeInsets.all(16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w700,
            color: context.pal.ink,
          ),
        ),
        const SizedBox(height: 8),
        ...children,
      ],
    ),
  ),
);

/// Settings > Transfer codes (import only in this slice; export is not mounted).
class TransferCodesPage extends StatelessWidget {
  const TransferCodesPage({
    super.key,
    required this.onScanImport,
    this.onImportFile,
    this.onExport,
  });
  final VoidCallback onScanImport;

  /// Opens the export page (ExportCodesPage). Null hides the Export card, so a
  /// build or flag without export shows nothing dead.
  final VoidCallback? onExport;

  /// Null when this platform has no file picker adapter yet.
  final VoidCallback? onImportFile;

  @override
  Widget build(BuildContext context) => ContentWidth(child: ListView(
    padding: const EdgeInsets.all(16),
    children: [
      _card(context, 'Import codes', [
        const Text(
          'Move accounts in from another app. Scan a Google Authenticator export or a normal setup QR code, or open a file. You review everything before anything is saved.',
        ),
        const SizedBox(height: 12),
        // One row at every phone width: the buttons shrink their text before
        // they ever wrap onto a second line.
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            if (onImportFile != null) ...[
              Flexible(
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                  onPressed: onImportFile,
                  child: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('Import file', maxLines: 1),
                  ),
                ),
              ),
              const SizedBox(width: 8),
            ],
            Flexible(
              child: FilledButton(
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
                onPressed: onScanImport,
                child: const FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text('Scan QR code', maxLines: 1),
                ),
              ),
            ),
          ],
        ),
        if (onImportFile != null) ...[
          const SizedBox(height: 8),
          const Text(
            'Aegis, 2FAS, Bitwarden and key-link lists. Password-protected files are not supported yet.',
          ),
        ],
      ]),
      if (onExport != null) ...[
        const SizedBox(height: 12),
        _card(context, 'Export codes', [
          const Text(
            'Show your accounts as Google Authenticator export QR codes, or save a file. This needs a fresh passkey confirmation. Anyone who sees these codes or the file can generate your sign-in codes, so only open them in private.',
          ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerRight,
            child: OutlinedButton.icon(
              onPressed: onExport,
              icon: const Icon(Icons.upload_outlined),
              label: const Text('Export'),
            ),
          ),
        ]),
      ],
    ],
  ));
}

String skippedLabel(SkippedEntry k) => k.accountName == null
    ? 'Entry ${k.position}'
    : (k.issuer == null ? k.accountName! : '${k.issuer} (${k.accountName})');

String skipReason(OtpFormatError e) => switch (e) {
  OtpFormatError.unsupportedType => 'counter-based or unsupported code type',
  OtpFormatError.unsupportedAlgorithm => 'unsupported algorithm',
  OtpFormatError.unsupportedDigits => 'unsupported number of digits',
  OtpFormatError.badSecret => 'the key is missing or invalid',
  OtpFormatError.notRepresentable =>
    'the name is empty or has a character OTPanda cannot keep, such as a colon',
  _ => 'not readable',
};

String _label(ImportPreviewLike i) =>
    i.issuer == null ? i.accountName : '${i.issuer} (${i.accountName})';

typedef ImportPreviewLike = ({String? issuer, String accountName});

/// Whole-batch review before any save. Cancel (or back) saves nothing.
class ImportReviewPage extends StatefulWidget {
  const ImportReviewPage({super.key, required this.model, required this.saver});
  final ImportReviewModel model;
  final ImportSaver saver;
  @override
  State<ImportReviewPage> createState() => _ImportReviewState();
}

class _ImportReviewState extends State<ImportReviewPage> {
  bool busy = false;
  String message = '';
  ImportSaveOutcome? result;
  Future<bool> Function()? acknowledgeResult;

  Future<void> save() async {
    final chosen = widget.model.selected();
    if (busy || chosen.isEmpty) return;
    setState(() {
      busy = true;
      message = '';
    });
    ImportSaveOutcome o;
    try {
      final s = widget.saver;
      o = result == ImportSaveOutcome.unknown && s is RecoverableImportSaver
          ? await s.reconcile()
          : await s.save(chosen);
    } catch (_) {
      o = ImportSaveOutcome.unknown;
    }
    if (!mounted) return;
    final source = widget.saver;
    acknowledgeResult = source is ImportAcknowledgementSource
        ? (source as ImportAcknowledgementSource).captureShownAcknowledgement()
        : null;
    setState(() {
      busy = false;
      result = o;
    });
    var cleanupFailed = false;
    if (o == ImportSaveOutcome.saved || o == ImportSaveOutcome.notSaved) {
      try {
        final ack = acknowledgeResult;
        if (ack != null && !await ack()) throw StateError('retire_failed');
      } catch (_) {
        cleanupFailed = true;
        if (mounted) {
          setState(
            () => message = 'The import result is confirmed. Final cleanup will finish when you return to Transfer codes.',
          );
        }
      }
    }
    switch (o) {
      case ImportSaveOutcome.blocked:
        setState(
          () => message = 'This import was not sent. Return to Transfer codes to check your earlier import first.',
        );
      case ImportSaveOutcome.capacity:
        setState(
          () => message = 'Import is busy right now. This selection was not submitted. Try again later.',
        );
      case ImportSaveOutcome.saved:
        // A clean success needs no page of its own: go back to where the
        // import started with a short note. Skipped entries or a cleanup
        // warning keep the page, since those need to be read.
        if (mounted && widget.model.skipped.isEmpty && !cleanupFailed) {
          final count = widget.model.selectedCount;
          final messenger = ScaffoldMessenger.maybeOf(context);
          Navigator.of(context).pop(true);
          messenger?.showSnackBar(
            SnackBar(
              content: Text(
                count == 1 ? 'Imported 1 account.' : 'Imported $count accounts.',
              ),
            ),
          );
        } else {
          setState(() => message = 'Import saved.');
        }
      case ImportSaveOutcome.notSaved:
        setState(() => message = 'Nothing was saved. You can try again.');
      case ImportSaveOutcome.cancelled:
        setState(() => message = 'Cancelled. Nothing was saved.');
      case ImportSaveOutcome.unknown:
        setState(
          () => message = 'We could not confirm whether your last import was saved. Check before importing again so you do not get duplicates.',
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.model;
    final multi = m.selectedCount > 1;
    final blocked = multi && !widget.saver.atomic;
    // One back arrow. After a save, leaving by it reports the save, exactly
    // like Done, so the accounts list still refreshes.
    final saved = result == ImportSaveOutcome.saved;
    return PopScope(
      canPop: !saved,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) Navigator.of(context).pop(true);
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            result == ImportSaveOutcome.saved
                ? 'Import saved'
                : 'Review import',
          ),
        ),
        body: ContentWidth(child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(
              result == ImportSaveOutcome.saved
                  ? '${m.selectedCount} ${m.selectedCount == 1 ? 'account was' : 'accounts were'} saved.'
                  : '${m.items.length} ${m.items.length == 1 ? 'account' : 'accounts'} found'
                        '${m.duplicateCount > 0 ? ', ${m.duplicateCount} possible duplicates' : ''}. Nothing is saved until you confirm.',
            ),
            if (m.hasNonDefaultPeriod)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text('Some codes use a custom period.'),
              ),
            const SizedBox(height: 8),
            for (var i = 0; i < m.items.length; i++)
              if (result == ImportSaveOutcome.saved)
                if (m.include[i])
                  ListTile(
                    title: Text(
                      _label((
                        issuer: m.items[i].issuer,
                        accountName: m.items[i].accountName,
                      )),
                    ),
                  )
                else
                  const SizedBox.shrink()
              else
                CheckboxListTile(
                  value: m.include[i],
                  onChanged: busy ? null : (_) => setState(() => m.toggle(i)),
                  // A possible duplicate stands out: highlighted row and a
                  // labelled badge, never tiny trailing text. It starts
                  // unchecked, so it is skipped unless ticked on purpose.
                  tileColor: m.items[i].duplicateOfExisting
                      ? context.pal.warning
                      : null,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  title: Text(
                    _label((
                      issuer: m.items[i].issuer,
                      accountName: m.items[i].accountName,
                    )),
                  ),
                  subtitle: m.items[i].duplicateOfExisting
                      ? const Padding(
                          padding: EdgeInsets.only(top: 4),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.warning_amber_rounded,
                                size: 16,
                                color: Colors.amber,
                              ),
                              SizedBox(width: 4),
                              Text(
                                'Possible duplicate',
                                style: TextStyle(fontWeight: FontWeight.w600),
                              ),
                            ],
                          ),
                        )
                      : null,
                ),
            if (m.skipped.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '${m.skipped.length} ${m.skipped.length == 1 ? 'entry' : 'entries'} cannot be imported:',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              for (final k in m.skipped)
                Text('${skippedLabel(k)}: ${skipReason(k.error)}'),
            ],
            if (blocked)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  'Importing several accounts at once is not available yet. Select one account, or wait for the next update.',
                ),
              ),
            if (message.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: OtpNotice(
                  message: message,
                  severity: result == ImportSaveOutcome.saved
                      ? OtpNoticeSeverity.success
                      : result == ImportSaveOutcome.cancelled
                      ? OtpNoticeSeverity.info
                      : OtpNoticeSeverity.error,
                  dismiss: OtpNoticeDismiss.persistent,
                ),
              ),
            const SizedBox(height: 8),
            if (result == ImportSaveOutcome.blocked)
              const SizedBox.shrink()
            else if (result == ImportSaveOutcome.saved ||
                result == ImportSaveOutcome.notSaved)
              FilledButton(
                onPressed: busy
                    ? null
                    : () async {
                        if (context.mounted) {
                          Navigator.of(context)
                              .pop(result == ImportSaveOutcome.saved);
                        }
                      },
                child: const Text('Done'),
              )
            else
              FilledButton(
                onPressed: busy || m.selectedCount == 0 || blocked
                    ? null
                    : save,
                child: Text(
                  result == ImportSaveOutcome.unknown
                      ? 'Check recovery'
                      : busy
                      ? 'Saving...'
                      : 'Import ${m.selectedCount} ${m.selectedCount == 1 ? 'account' : 'accounts'}',
                ),
              ),
            if (result != ImportSaveOutcome.saved)
              TextButton(
                onPressed: busy ? null : () => Navigator.of(context).pop(false),
                child: const Text('Cancel'),
              ),
          ],
        )),
      ),
    );
  }
}
