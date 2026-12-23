import '../otp_notice.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../content_width.dart';

import '../app_theme.dart';
import '../offline_totp/import_outcome.dart';
import '../offline_totp/otp_account.dart';
import 'import_review.dart';
import 'import_review_presentation.dart';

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
    this.importBusy = false,
  });
  final VoidCallback onScanImport;
  final bool importBusy;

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
        Text(
          'Scan a setup or Google Authenticator export QR code'
          '${onImportFile == null ? '' : ', or import a file'}. '
          'Review before saving.',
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
                  onPressed: importBusy ? null : onImportFile,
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
                onPressed: importBusy ? null : onScanImport,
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
            'Files: Aegis, 2FAS, Bitwarden and key-link lists. No password-protected files.',
          ),
        ],
      ]),
      if (onExport != null) ...[
        const SizedBox(height: 12),
        _card(context, 'Export codes', [
          const Text(
            'Export as Google Authenticator QR codes or a file. '
            'Anyone with the export can generate your sign-in codes. '
            'Keep it private.',
          ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerRight,
            child: OutlinedButton.icon(
              onPressed: importBusy ? null : onExport,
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
class ImportReviewPage extends StatelessWidget {
  const ImportReviewPage({super.key, required this.model, required this.saver});
  final ImportReviewModel model;
  final ImportSaver saver;

  @override
  Widget build(BuildContext context) => KeyedSubtree(
    key: ObjectKey(model),
    child: _ImportReviewPanel(
      key: ObjectKey(saver),
      model: model,
      saver: saver,
    ),
  );
}

class _ImportReviewPanel extends StatefulWidget {
  const _ImportReviewPanel({
    super.key,
    required this.model,
    required this.saver,
  });
  final ImportReviewModel model;
  final ImportSaver saver;

  @override
  State<_ImportReviewPanel> createState() => _ImportReviewState();
}

class _ImportReviewState extends State<_ImportReviewPanel> {
  late final _providers = ProviderContainer(
    overrides: [
      importReviewPresentation.overrideWith(
        () => ImportReviewPresentation(widget.model.include),
      ),
    ],
  );

  ImportReviewPresentation get _view =>
      _providers.read(importReviewPresentation.notifier);

  @override
  void dispose() {
    _providers.dispose();
    super.dispose();
  }

  Future<void> save() async {
    if (!mounted) return;
    final saver = widget.saver, model = widget.model;
    final recoverable = saver is RecoverableImportSaver ? saver : null;
    final attempt = _view.start(
      atomic: saver.atomic,
      recoverable: recoverable != null,
    );
    if (attempt == null) return;
    ImportSaveOutcome result;
    try {
      result = attempt.result == ImportSaveOutcome.unknown
          ? await recoverable!.reconcile()
          : await saver.save(model.selected(selection: attempt.included));
    } catch (_) {
      result = ImportSaveOutcome.unknown;
    }
    if (!mounted) return;
    var cleanupFailed = false;
    if (result == ImportSaveOutcome.saved ||
        result == ImportSaveOutcome.notSaved) {
      _view.settling(result);
      try {
        // Capture the acknowledgement binding from this exact saver/attempt.
        if (saver is ImportAcknowledgementSource) {
          final ack = (saver as ImportAcknowledgementSource)
              .captureShownAcknowledgement();
          cleanupFailed = !await ack();
        }
      } catch (_) {
        cleanupFailed = true;
      }
      if (!mounted) return;
    }
    final message = switch (result) {
      ImportSaveOutcome.blocked => 'This import was not sent. Return to Transfer codes to check your earlier import first.',
      ImportSaveOutcome.capacity => 'Import is busy right now. This selection was not submitted. Try again later.',
      ImportSaveOutcome.saved => 'Import saved.',
      ImportSaveOutcome.notSaved => 'Nothing was saved. You can try again.',
      ImportSaveOutcome.cancelled => 'Cancelled. Nothing was saved.',
      ImportSaveOutcome.unknown => 'We could not confirm whether your last import was saved. Check before importing again so you do not get duplicates.',
    };
    final cleanup = cleanupFailed
        ? ' Final cleanup will finish when you return to Transfer codes.'
        : '';
    _view.finish(result, '$message$cleanup');
    if (result == ImportSaveOutcome.saved &&
        model.skipped.isEmpty &&
        !cleanupFailed &&
        ModalRoute.of(context)?.isCurrent == true &&
        Navigator.of(context).canPop()) {
      final count = attempt.selectedCount;
      final messenger = ScaffoldMessenger.maybeOf(context);
      Navigator.of(context).pop(true);
      messenger?.showSnackBar(
        SnackBar(
          content: Text(
            count == 1 ? 'Imported 1 account.' : 'Imported $count accounts.',
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _buildReview(context, ref.watch(importReviewPresentation)),
    ),
  );

  Widget _buildReview(BuildContext context, ImportReviewView view) {
    final m = widget.model;
    final (:busy, :result, :message, :included) = view;
    final multi = view.selectedCount > 1;
    final blocked = multi && !widget.saver.atomic;
    final recoverable = widget.saver is RecoverableImportSaver;
    // One back arrow. After a save, leaving by it reports the save, exactly
    // like Done, so the accounts list still refreshes.
    final saved = result == ImportSaveOutcome.saved;
    return PopScope(
      canPop: !saved,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && saved) Navigator.of(context).pop(true);
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            result == ImportSaveOutcome.saved
                ? 'Import saved'
                : 'Review import',
          ),
        ),
        body: ContentWidth(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text(
                result == ImportSaveOutcome.saved
                    ? '${view.selectedCount} ${view.selectedCount == 1 ? 'account was' : 'accounts were'} saved.'
                    : '${m.items.length} ${m.items.length == 1 ? 'account' : 'accounts'} found'
                          '${m.duplicateCount > 0 ? ', ${m.duplicateCount} possible ${m.duplicateCount == 1 ? 'duplicate' : 'duplicates'}' : ''}. Nothing is saved until you confirm.',
              ),
              if (m.hasNonDefaultPeriod)
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text('Some codes use a custom period.'),
                ),
              const SizedBox(height: 8),
              for (var i = 0; i < m.items.length; i++)
                if (result == ImportSaveOutcome.saved)
                  if (included[i])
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
                    value: included[i],
                    onChanged: !view.editable
                        ? null
                        : (_) {
                            if (mounted) _view.toggle(i);
                          },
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
                    dismiss: OtpNoticeDismiss.manual,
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
                  onPressed:
                      view.canStart(
                        atomic: widget.saver.atomic,
                        recoverable: recoverable,
                      )
                      ? save
                      : null,
                  child: Text(
                    result == ImportSaveOutcome.unknown
                        ? (recoverable
                              ? 'Check recovery'
                              : 'Recovery unavailable')
                        : busy
                        ? 'Saving...'
                        : 'Import ${view.selectedCount} ${view.selectedCount == 1 ? 'account' : 'accounts'}',
                  ),
                ),
              if (result != ImportSaveOutcome.saved)
                TextButton(
                  onPressed: busy
                      ? null
                      : () => Navigator.of(context).pop(false),
                  child: const Text('Cancel'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
