import '../otp_notice.dart';
import 'dart:async';

import 'package:material_ui/material_ui.dart';
import '../content_width.dart';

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

/// Like [ExportFileSaver], plus [live]: a non-secret operation check. It turns
/// false only on an explicit end (Back, dispose, a new attempt, detach). The
/// chooser taking the app to inactive/hidden/paused does NOT end it. The saver
/// must not write after [live] is false.
typedef ExportFileSaverLive =
    Future<bool> Function(String fileName, String text, bool Function() live);

/// What the person picks on the first screen. QR codes are for Google
/// Authenticator; the rest are files.
enum _Choice {
  qr('Google Authenticator', 'Scan QR codes', Icons.qr_code_2, null, null),
  aegis(
    'Aegis',
    'JSON file',
    Icons.description_outlined,
    ExportFileFormat.aegisPlain,
    'otpanda-aegis.json',
  ),
  bitwardenJson(
    'Bitwarden JSON',
    'JSON file',
    Icons.description_outlined,
    ExportFileFormat.bitwardenJson,
    'otpanda-bitwarden.json',
  ),
  bitwardenCsv(
    'Bitwarden CSV',
    'CSV file',
    Icons.table_chart_outlined,
    ExportFileFormat.bitwardenCsv,
    'otpanda-bitwarden.csv',
  ),
  keyLinks(
    'Key links',
    'Text file of otpauth links',
    Icons.link,
    ExportFileFormat.otpauthList,
    'otpanda-keys.txt',
  );

  const _Choice(
    this.title,
    this.subtitle,
    this.icon,
    this.format,
    this.fileName,
  );
  final String title, subtitle;
  final IconData icon;
  final ExportFileFormat? format;
  final String? fileName;
}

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
    this.saveFileLive,
    this.newUuid,
    this.savedText = 'File saved.',
    this.saveFailureText = 'Not saved.',
    this.onBack,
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

  /// The one back arrow. On the QR step it returns to the format tiles. On the
  /// tiles it calls this (the previous step); when null it leaves the route.
  final VoidCallback? onBack;

  /// When null the file formats are not offered (no save adapter on this
  /// platform yet).
  final ExportFileSaver? saveFile;

  /// Preferred over [saveFile] when given.
  final ExportFileSaverLive? saveFileLive;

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
  _Choice? chosen;
  String message = '';
  OtpNoticeSeverity messageSeverity = OtpNoticeSeverity.error;
  int exportGeneration = 0;
  bool foreground = true;

  /// True from the moment opened secrets exist only in this attempt's local
  /// list (before they are held on screen or encoded) until they are held,
  /// handed to the encoder, or released. Leaving the foreground then wipes.
  bool _inFlightSecrets = false;

  /// Non-secret token of the file save in progress (the chooser is open or the
  /// commit is pending). The raw entries are already released then; only the
  /// saver holds the encoded text. Cleared by every explicit end.
  Object? _saveToken;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  Completer<void>? _resumeGate;

  void _wakeWaiter() {
    final g = _resumeGate;
    _resumeGate = null;
    if (g != null && !g.isCompleted) g.complete();
  }

  /// Waits while the app is only `inactive` (the system passkey sheet is
  /// closing and the app is not yet resumed). A result that arrives in that
  /// window is not adopted, rendered or saved until the app is resumed. A
  /// hidden/paused/detached state or a dispose ends the attempt (generation
  /// changes) and the caller discards the result.
  Future<void> _untilResumed(int generation) async {
    while (mounted && generation == exportGeneration && !foreground) {
      _resumeGate ??= Completer<void>();
      await _resumeGate!.future;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    // The system passkey sheet only makes the app `inactive`. That keeps an
    // attempt that holds no secrets yet, but nothing is adopted or shown until
    // resumed. Once secrets are on screen, any non-resumed state hides them.
    // hidden/paused/detached always end the attempt.
    if (s == AppLifecycleState.resumed) {
      foreground = true;
      _wakeWaiter();
      return;
    }
    foreground = false;
    // The file chooser always takes the app away: that is the expected
    // privacy transition, not a cancel. Nothing secret is held then. The saver
    // itself decides, after the chooser, whether the app came back (bounded)
    // for the same owner; only detach is an explicit end.
    if (_saveToken != null && s != AppLifecycleState.detached) return;
    if (s == AppLifecycleState.inactive && held == null) return;
    // No secret exists yet (the system passkey sheet may take the app to
    // hidden or paused): the attempt stays behind the busy state, and nothing
    // is posted, adopted, shown or saved until resumed (the transport and
    // [settle] wait). Once a secret exists, or on detach, leaving wipes.
    if (held == null && !_inFlightSecrets && s != AppLifecycleState.detached) {
      return;
    }
    _drop();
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

  void _drop({bool quiet = false}) {
    ++exportGeneration;
    _saveToken = null;
    _inFlightSecrets = false;
    _wakeWaiter();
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
        messageSeverity = OtpNoticeSeverity.info;
        message = quiet ? '' : 'Hidden. Choose a format and confirm with your passkey to show them again.';
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ++exportGeneration;
    _saveToken = null;
    _wakeWaiter();
    _endSourceAttempt();
    _release();
    uris = null;
    super.dispose();
  }

  /// Tapping a format tile is the only start: it goes straight to the passkey
  /// check, then shows the QR codes or writes the chosen file. [chosen] marks
  /// the tile that is working.
  Future<void> start(_Choice choice) async {
    if (busy || !foreground) return;
    final generation = ++exportGeneration;
    _saveToken = null;
    bool active() => mounted && foreground && generation == exportGeneration;
    Future<void> settle() => _untilResumed(generation);
    setState(() {
      busy = true;
      chosen = choice;
      message = '';
      messageSeverity = OtpNoticeSeverity.error;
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
      _inFlightSecrets = true;
      await settle();
      if (!active()) {
        // A late result is never shown and its secrets are overwritten.
        for (final e in all) {
          e.dispose();
        }
        return;
      }
      final unavailableNow = () {
        final src = widget.entries;
        return src is ExportPartial
            ? (src as ExportPartial).unavailableCount
            : 0;
      }();
      final file = choice.format;
      if (file != null) {
        // File formats: encode and hand to the saver right away, then drop the
        // secrets. Nothing stays on screen.
        final owned = all;
        all = null; // the saver path releases them in every outcome
        // _inFlightSecrets stays set while the saver runs, so leaving the
        // foreground there keeps the prior behaviour (drop + Hidden message).
        final text = await _encodeAndSave(
          file,
          choice.fileName!,
          owned,
          unavailableNow,
        );
        // The chooser may have returned before Flutter reports `resumed`:
        // render the (non-secret) result only when foreground again.
        if (text != null) {
          await settle();
          if (active()) setState(() => message = text);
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
      if (u == null) {
        // No QR can be made: say why and go back to the tiles. The secrets are
        // not kept.
        setState(() {
          message = g.unencodable.isEmpty
              ? 'There are no accounts to export.'
              : 'No QR code was made. Google Authenticator cannot hold the text of ${g.unencodable.length} account${g.unencodable.length == 1 ? '' : 's'} exactly, and nothing was changed: ${g.unencodable.map((e) => showSafely(e.label ?? e.accountName)).join(', ')}. Choose a file format instead, or rename them.';
        });
        return;
      }
      final keep = all;
      all = null;
      _inFlightSecrets = false;
      setState(() {
        held = keep;
        blocked = const [];
        displayNameNote = keep.any((e) => e.labelDiffers);
        unavailable = unavailableNow;
        uris = u;
        notes = plan;
        shown = 0;
        message = '';
      });
    } on ExportAuthException catch (e) {
      await settle();
      if (active()) {
        messageSeverity = e.outcome == ExportAuthOutcome.cancelled
            ? OtpNoticeSeverity.info : OtpNoticeSeverity.error;
        setState(
          () => message = switch (e.outcome) {
            ExportAuthOutcome.cancelled => 'Cancelled. Nothing was shown.',
            ExportAuthOutcome.unavailable => 'Passkey confirmation is not available in this app yet. Nothing was shown.',
            _ => 'Confirmation failed. Nothing was shown.',
          },
        );
      }
    } on ExportTooManyException catch (e) {
      await settle();
      if (active()) {
        setState(
          () => message =
              'You have more than ${e.max} accounts. One export holds up to ${e.max}, so choose up to ${e.max} accounts and export again. Nothing was shown.',
        );
      }
    } on ExportChangedException {
      await settle();
      if (active()) {
        setState(
          () => message = 'Your accounts changed while you confirmed. Nothing was shown. Start the export again.',
        );
      }
    } on ExportRefusedException catch (e) {
      await settle();
      if (active()) {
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
      await settle();
      if (active()) {
        setState(() => message = 'Export failed. Nothing was shown.');
      }
    } finally {
      if (generation == exportGeneration) _inFlightSecrets = false;
      if (all != null) {
        for (final e in all) {
          e.dispose();
        }
      }
      if (mounted) {
        setState(() {
          busy = false;
          chosen = null;
        });
      }
    }
  }

  /// Encodes [all] and gives it to the saver, then releases the secrets in every
  /// outcome. Returns the message to show.
  Future<String?> _encodeAndSave(
    ExportFileFormat f,
    String name,
    List<ExportedEntry> all,
    int unavailableCount,
  ) async {
    final plain = widget.saveFile, liveSaver = widget.saveFileLive;
    final uuid = widget.newUuid;
    final token = Object();
    try {
      if ((plain == null && liveSaver == null) || uuid == null) {
        return 'Saving files is not available in this app yet. Nothing was saved.';
      }
      final enc = encodeExportEntries(f, all, newUuid: uuid);
      final text = enc.text;
      if (text == null) {
        return 'Not saved. This format cannot hold the text of ${enc.unencodable.length} account${enc.unencodable.length == 1 ? '' : 's'} exactly: ${enc.unencodable.map((e) => showSafely(e.label ?? e.accountName)).join(', ')}. Nothing was changed. Try Bitwarden JSON or Aegis.';
      }
      // Encoding is complete. Do not retain raw seed buffers while a
      // platform chooser is open; the encoded string belongs to the saver.
      for (final e in all) {
        e.dispose();
      }
      bool live() => identical(_saveToken, token) && mounted;
      final bool ok;
      if (liveSaver != null) {
        _inFlightSecrets = false; // raw entries are gone; no secret is held
        _saveToken = token;
        ok = await liveSaver(name, text, live);
        // Explicitly ended (Back, dispose, new attempt, detach): say nothing.
        if (!live()) return null;
      } else {
        // A plain saver cannot be told about the chooser: leaving the app
        // still drops the attempt (older behaviour).
        ok = await plain!(name, text);
      }
      final extra = [
        if (enc.notCarried.contains(ExportNotCarried.displayName)) 'Display names that differ from the account name are not in this format.',
        if (enc.notCarried.contains(ExportNotCarried.catalogId))
          'Catalog links are not included.',
        if (ok && unavailableCount > 0)
          'Not included: $unavailableCount account${unavailableCount == 1 ? '' : 's'} that could not be exported. This is not a complete export. Nothing was changed.',
      ].join(' ');
      messageSeverity = ok
          ? unavailableCount > 0 ? OtpNoticeSeverity.warning : OtpNoticeSeverity.success
          : OtpNoticeSeverity.error;
      return ok
          ? (extra.isEmpty ? widget.savedText : '${widget.savedText} $extra')
          : widget.saveFailureText;
    } on ExportSaveUnavailable {
      return 'Saving files is not available in this app yet. Nothing was saved.';
    } catch (_) {
      return 'Could not save the file.';
    } finally {
      if (identical(_saveToken, token)) _saveToken = null;
      for (final e in all) {
        e.dispose();
      }
    }
  }

  void _back() {
    if (held != null) {
      _drop(quiet: true);
      return;
    }
    // Leaving while the passkey check is running ends the attempt; a late
    // result is never shown.
    if (busy) {
      ++exportGeneration;
      _saveToken = null;
      _wakeWaiter();
      _endSourceAttempt();
    }
    final b = widget.onBack;
    if (b != null) {
      b();
    } else {
      Navigator.of(context).maybePop();
    }
  }

  String _what(GoogleExportNote n) => switch (n.change) {
    GoogleExportChange.periodDropped =>
      'uses ${n.from} s codes. Google Authenticator will use 30 s, so its codes will not match',
    GoogleExportChange.digitsAdjusted =>
      'uses ${n.from} digits. Google Authenticator will use 6',
  };

  Widget _tile(_Choice c) => Card(
    margin: const EdgeInsets.only(bottom: 8),
    child: ListTile(
      key: Key('export-format-${c.name}'),
      enabled: !busy,
      leading: Icon(c.icon),
      title: Text(c.title),
      subtitle: Text(c.subtitle),
      trailing: busy && chosen == c
          ? const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.chevron_right),
      onTap: busy ? null : () => start(c),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final u = uris;
    final files =
        (widget.saveFile != null || widget.saveFileLive != null) &&
        widget.newUuid != null;
    final atQr = held != null;
    return PopScope(
      canPop: !atQr && widget.onBack == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            key: const Key('export-back'),
            tooltip: 'Back',
            icon: const Icon(Icons.arrow_back),
            onPressed: _back,
          ),
          title: Text(atQr ? 'Scan codes' : 'Export format'),
        ),
        body: ContentWidth(child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            // Results and errors sit above the tiles so they are never scrolled out of view.
            if (message.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: OtpNotice(message: message, key: const Key('export-message'), severity: messageSeverity, dismiss: OtpNoticeDismiss.persistent),
              ),
            if (!atQr) ...[
              const Text(
                'Which format do you want? You will confirm with your passkey after you choose.',
              ),
              const SizedBox(height: 12),
              _tile(_Choice.qr),
              if (files)
                for (final c in _Choice.values)
                  if (c.format != null) _tile(c),
              const SizedBox(height: 4),
              Text(
                files
                    ? 'Make sure nobody can see your screen. Files hold your keys in plain text, so keep them private and delete them after use.'
                    : 'Make sure nobody can see your screen.',
              ),
              if (files) ...[
                const SizedBox(height: 4),
                const Text(exportMetadataNote),
              ],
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
              if (unavailable > 0)
                Text(
                  'Not included: $unavailable account${unavailable == 1 ? '' : 's'} that could not be exported. This is not a complete export. Nothing was changed.',
                  key: const Key('export-unavailable'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              if (displayNameNote)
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
                      onPressed: shown > 0
                          ? () => setState(() => shown--)
                          : null,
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
              TextButton(onPressed: _back, child: const Text('Hide codes')),
            ],
          ],
        )),
      ),
    );
  }
}
