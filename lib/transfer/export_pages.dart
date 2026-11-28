import 'package:material_ui/material_ui.dart';

import 'export_encoders.dart';
import 'export_entry.dart';
import 'export_plan.dart';
import 'qr_view.dart';
import 'export_transport.dart';
import 'sealed_export_source.dart';

/// Saves text the user chose to export (a file save or share sheet owned by
/// the shell). Must never log or copy. Returns true when the user saved it.
/// Thrown by a saver whose platform has no file-save adapter at all, so the
/// page can say so instead of blaming a cancelled or failed save.
class ExportSaveUnavailable implements Exception {
  const ExportSaveUnavailable();
}

typedef ExportFileSaver = Future<bool> Function(String fileName, String text);

/// Reauth, then Google export QR codes, and optionally files in other formats.
/// Secrets stay in memory while this page is open and are dropped on dispose and
/// when the app leaves the foreground.
class ExportCodesPage extends StatefulWidget {
  const ExportCodesPage({
    super.key,
    this.source,
    this.entries,
    this.batchId = 1,
    this.saveFile,
    this.newUuid,
    this.savedText = 'File saved.',
    this.saveFailureText = 'Not saved.',
  }) : assert((source == null) != (entries == null));

  /// Exactly one of [source] (accounts, older shape) and [entries] (raw entries
  /// from the sealed export, which keep their exact label text) is given.
  final SeedExportSource? source;
  final ExportEntrySource? entries;
  final int batchId;

  /// What to say after the saver returns true. A browser download cannot tell
  /// whether the person finished saving, so the web host passes its own text.
  final String savedText;
  final String saveFailureText;

  /// When null the file formats are not offered (no save adapter on this
  /// platform yet).
  final ExportFileSaver? saveFile;

  /// Fresh version-4 UUID per call, for Aegis and Bitwarden files.
  final String Function()? newUuid;
  @override
  State<ExportCodesPage> createState() => _ExportState();
}

class _ExportState extends State<ExportCodesPage> with WidgetsBindingObserver {
  List<ExportedEntry>? held;
  List<ExportedEntry> blocked = const [];
  bool displayNameNote = false;
  int unavailable = 0;
  List<String>? uris;
  List<GoogleExportNote> notes = const [];
  int shown = 0;
  bool busy = false;
  String message = '';
  int exportGeneration = 0;
  bool foreground = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    foreground = s == AppLifecycleState.resumed;
    if (!foreground) _drop();
  }

  void _endSourceAttempt() {
    final Object? s = widget.entries ?? widget.source;
    if (s is ExportCancelable) s.cancel();
  }

  void _release() {
    final h = held;
    held = null;
    if (h != null) {
      for (final e in h) {
        e.dispose();
      }
    }
  }

  void _drop() {
    ++exportGeneration;
    _endSourceAttempt();
    _release();
    if (mounted) {
      setState(() {
        blocked = const [];
        displayNameNote = false;
        unavailable = 0;
        uris = null;
        notes = const [];
        shown = 0;
        message = 'Hidden. Confirm with your passkey to show the codes again.';
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ++exportGeneration;
    _endSourceAttempt();
    _release();
    uris = null;
    super.dispose();
  }

  Future<void> start() async {
    if (busy || !foreground) return;
    final generation = ++exportGeneration;
    bool active() => mounted && foreground && generation == exportGeneration;
    setState(() {
      busy = true;
      message = '';
    });
    List<ExportedEntry>? all;
    try {
      final raw = widget.entries;
      if (raw != null) {
        all = await raw.exportEntries();
      } else {
        final accounts = await widget.source!.exportAll();
        all = [
          for (var i = 0; i < accounts.length; i++)
            ExportedEntry.fromAccount(accounts[i], 'a$i'),
        ];
      }
      if (!active()) {
        // A late result is never shown and its secrets are overwritten.
        for (final e in all) {
          e.dispose();
        }
        return;
      }
      final g = googleAccountsOf(all);
      List<String>? u;
      var plan = const <GoogleExportNote>[];
      if (g.unencodable.isEmpty) {
        final p = planGoogleExport(g.accounts);
        u = googleExportUris(p.accounts, batchId: widget.batchId);
        plan = p.notes;
      }
      if (!mounted) {
        for (final e in all) {
          e.dispose();
        }
        return;
      }
      final keep = all;
      all = null;
      setState(() {
        held = keep;
        blocked = g.unencodable;
        displayNameNote = keep.any((e) => e.labelDiffers);
        final src = widget.entries;
        unavailable = src is ExportPartial
            ? (src as ExportPartial).unavailableCount
            : 0;
        uris = u;
        notes = plan;
        shown = 0;
        message = g.unencodable.isEmpty && u == null
            ? 'There are no accounts to export.'
            : '';
      });
    } on ExportAuthException catch (e) {
      if (mounted) {
        setState(
          () => message = switch (e.outcome) {
            ExportAuthOutcome.cancelled => 'Cancelled. Nothing was shown.',
            ExportAuthOutcome.unavailable =>
              'Passkey confirmation is not available in this app yet. Nothing was shown.',
            _ => 'Confirmation failed. Nothing was shown.',
          },
        );
      }
    } on ExportTooManyException catch (e) {
      if (mounted) {
        setState(
          () => message =
              'You have more than ${e.max} accounts. One export holds up to ${e.max}, so choose up to ${e.max} accounts and export again. Nothing was shown.',
        );
      }
    } on ExportChangedException {
      if (mounted) {
        setState(
          () => message = 'Your accounts changed while you confirmed. Nothing was shown. Start the export again.',
        );
      }
    } on ExportRefusedException catch (e) {
      if (mounted) {
        setState(
          () => message = switch (e.reason) {
            ExportRefusal.passkeyRequired => 'Export needs a passkey on your account. Add one first. Nothing was shown.',
            ExportRefusal.nothingToExport =>
              'There are no accounts that can be exported. Nothing was shown.',
            ExportRefusal.rateLimited =>
              'Too many export attempts. Try again later. Nothing was shown.',
            ExportRefusal.identityMismatch => 'Your signed-in account changed. Nothing was shown. Start the export again.',
            ExportRefusal.invalid =>
              'Those accounts cannot be exported. Nothing was shown.',
          },
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() => message = 'Export failed. Nothing was shown.');
      }
    } finally {
      if (all != null) {
        for (final e in all) {
          e.dispose();
        }
      }
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> save(ExportFileFormat f, String name) async {
    final all = held, saver = widget.saveFile, uuid = widget.newUuid;
    if (all == null || saver == null || uuid == null || busy) return;
    setState(() => busy = true);
    try {
      final enc = encodeExportEntries(f, all, newUuid: uuid);
      final text = enc.text;
      if (text == null) {
        if (mounted) {
          setState(
            () => message =
                'Not saved. This format cannot hold the text of ${enc.unencodable.length} account${enc.unencodable.length == 1 ? '' : 's'} exactly: ${enc.unencodable.map((e) => showSafely(e.label ?? e.accountName)).join(', ')}. Nothing was changed. Try Bitwarden JSON or Aegis.',
          );
        }
      } else {
        final ok = await saver(name, text);
        final extra = [
          if (enc.notCarried.contains(ExportNotCarried.displayName)) 'Display names that differ from the account name are not in this format.',
          if (enc.notCarried.contains(ExportNotCarried.catalogId))
            'Catalog links are not included.',
        ].join(' ');
        if (mounted) {
          setState(
            () => message = ok
                ? (extra.isEmpty
                      ? widget.savedText
                      : '${widget.savedText} $extra')
                : widget.saveFailureText,
          );
        }
      }
    } on ExportSaveUnavailable {
      if (mounted) {
        setState(
          () => message =
              'Saving files is not available in this app yet. Nothing was saved.',
        );
      }
    } catch (_) {
      if (mounted) setState(() => message = 'Could not save the file.');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  String _what(GoogleExportNote n) => switch (n.change) {
    GoogleExportChange.periodDropped =>
      'uses ${n.from} s codes. Google Authenticator will use 30 s, so its codes will not match',
    GoogleExportChange.digitsAdjusted =>
      'uses ${n.from} digits. Google Authenticator will use 6',
  };

  @override
  Widget build(BuildContext context) {
    final u = uris;
    return Scaffold(
      appBar: AppBar(title: const Text('Export codes')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (held == null) ...[
            const Text(
              'You will confirm with your passkey. Then your accounts appear as QR codes you scan with Google Authenticator. Make sure nobody can see your screen.',
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: busy ? null : start,
              child: Text(busy ? 'Waiting...' : 'Confirm with passkey'),
            ),
          ] else ...[
            if (notes.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                'Google Authenticator cannot keep ${notes.length == 1 ? 'one setting' : '${notes.length} settings'} exactly. They are exported anyway, and those accounts may show different codes in Google Authenticator:',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              for (final n in notes)
                Text(
                  '${n.issuer == null ? n.accountName : '${n.issuer} (${n.accountName})'} ${_what(n)}.',
                ),
            ],
            if (blocked.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                'No QR code was made. Google Authenticator cannot hold the text of ${blocked.length} account${blocked.length == 1 ? '' : 's'} exactly, and nothing was changed: ${blocked.map((e) => showSafely(e.label ?? e.accountName)).join(', ')}. Save a file instead, or rename them.',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ],
            if (unavailable > 0)
              Text(
                'Not included: $unavailable account${unavailable == 1 ? '' : 's'} that could not be exported. This is not a complete export. Nothing was changed.',
                key: const Key('export-unavailable'),
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            if (displayNameNote && u != null)
              const Text(
                'Display names that differ from the account name are not carried by Google Authenticator.',
              ),
            const SizedBox(height: 12),
            if (u != null) ...[
              Text(
                'QR code ${shown + 1} of ${u.length}. Scan each one in Google Authenticator.',
              ),
              const SizedBox(height: 12),
              Center(child: QrView(u[shown])),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  OutlinedButton(
                    onPressed: shown > 0 ? () => setState(() => shown--) : null,
                    child: const Text('Previous'),
                  ),
                  OutlinedButton(
                    onPressed: shown < u.length - 1
                        ? () => setState(() => shown++)
                        : null,
                    child: const Text('Next'),
                  ),
                ],
              ),
            ],
            if (widget.saveFile != null && widget.newUuid != null) ...[
              const SizedBox(height: 12),
              const Text(
                'Or save a file for another app. Files hold your keys in plain text, so keep them private and delete them after use.',
              ),
              Wrap(
                spacing: 8,
                children: [
                  OutlinedButton(
                    onPressed: busy
                        ? null
                        : () => save(
                            ExportFileFormat.aegisPlain,
                            'otpanda-aegis.json',
                          ),
                    child: const Text('Aegis'),
                  ),
                  OutlinedButton(
                    onPressed: busy
                        ? null
                        : () => save(
                            ExportFileFormat.bitwardenJson,
                            'otpanda-bitwarden.json',
                          ),
                    child: const Text('Bitwarden JSON'),
                  ),
                  OutlinedButton(
                    onPressed: busy
                        ? null
                        : () => save(
                            ExportFileFormat.bitwardenCsv,
                            'otpanda-bitwarden.csv',
                          ),
                    child: const Text('Bitwarden CSV'),
                  ),
                  OutlinedButton(
                    onPressed: busy
                        ? null
                        : () => save(
                            ExportFileFormat.otpauthList,
                            'otpanda-keys.txt',
                          ),
                    child: const Text('Key links'),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Text(exportMetadataNote),
            ],
            TextButton(onPressed: _drop, child: const Text('Hide codes')),
          ],
          if (message.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(message),
            ),
        ],
      ),
    );
  }
}
