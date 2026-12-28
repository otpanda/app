import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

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
import 'transfer_flow_presentation.dart';
import 'transfer_pages.dart';
import 'universal_scanner.dart';

/// Import-only shell-owned composition. The shell supplies owner-bound saver/source and retires this
/// widget when its verified session or local-unlock generation changes.
class TransferFlow extends StatelessWidget {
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
  Widget build(BuildContext context) =>
      _TransferFlowPanel(key: ObjectKey(saver), flow: this);
}

class _TransferFlowPanel extends StatefulWidget {
  const _TransferFlowPanel({super.key, required this.flow});
  final TransferFlow flow;
  @override
  State<_TransferFlowPanel> createState() => _TransferFlowState();
}

class _TransferFlowState extends State<_TransferFlowPanel> {
  static const inviteHint = 'Open this sharing link in OTPanda to accept it.';
  TransferFlow get flow => widget.flow;
  final _providers = ProviderContainer();
  TransferFlowPresentation get _view =>
      _providers.read(transferFlowPresentation.notifier);
  Route<dynamic>? _activeImportRoute;

  @override
  void dispose() {
    final route = _activeImportRoute;
    _activeImportRoute = null;
    if (route != null) {
      scheduleMicrotask(() {
        final navigator = route.navigator;
        if (route.isActive && navigator != null && navigator.mounted) {
          navigator.removeRoute(route);
        }
      });
    }
    _providers.dispose();
    super.dispose();
  }

  Future<T?> _openImport<T>(WidgetBuilder builder) async {
    if (!mounted) return null;
    final route = MaterialPageRoute<T>(builder: builder);
    _activeImportRoute = route;
    try {
      return await Navigator.of(context).push<T>(route);
    } finally {
      if (identical(_activeImportRoute, route)) _activeImportRoute = null;
    }
  }

  Future<void> review(ImportOutcome outcome) async {
    if (!mounted) return;
    final current = flow;
    final model = ImportReviewModel.fromOutcome(
      outcome,
      existing: current.existing,
    );
    final saved = await _openImport<bool>(
      (_) => ImportReviewPage(model: model, saver: current.saver),
    );
    if (!mounted) return;
    try {
      if (saved == true) await current.onSaved?.call();
    } catch (_) {
      if (mounted) {
        _view.notice('Import saved, but the accounts list could not refresh.');
      }
    } finally {
      if (mounted) await current.onReviewClosed?.call();
    }
  }

  Future<void> scan() async {
    if (!mounted || !_view.begin()) return;
    try {
      final result = await _openImport<ScanOutcome>(
        (_) => const UniversalScannerPage(),
      );
      if (!mounted || result == null) return;
      switch (result) {
        case ScannedSharingInvite(:final token):
          final onInvite = flow.onInvite;
          if (onInvite != null) {
            await onInvite(token);
          } else {
            _view.notice(inviteHint);
          }
        case ScannedMigration(:final outcome):
          await review(outcome);
        case ScannedSingle(:final value):
          try {
            await review(ImportOutcome([parseOtpauthUri(value.uri)], const []));
          } on OtpFormatException catch (e) {
            // A counter-based code is not a broken link: it is a kind OTPanda
            // does not do, and saying so is the difference between "try again"
            // and "this account cannot live here".
            if (mounted) {
              _view.notice(
                e.error == OtpFormatError.unsupportedType
                    ? "Counter-based codes aren't supported."
                    : 'That setup code could not be imported.',
              );
            }
          }
      }
    } finally {
      if (mounted) _view.finish();
    }
  }

  Future<void> file() async {
    if (!mounted) return;
    final read = flow.readFile;
    if (read == null || !_view.begin()) return;
    try {
      final text = await read();
      if (text != null && mounted) await review(parseImportFile(text));
    } on OtpFormatException catch (e) {
      if (mounted) {
        _view.notice(
          e.error == OtpFormatError.encrypted
              ? 'Password-protected files are not supported yet.'
              : 'That file could not be imported. Nothing was saved.',
        );
      }
    } on ImportPickerException catch (e) {
      if (mounted) {
        _view.notice(
          e.error == ImportPickerError.unavailable
              ? 'Opening files is not available in this app yet. Nothing was saved.'
              : 'Could not open the file. Nothing was saved.',
        );
      }
    } catch (_) {
      if (mounted) _view.notice('Could not open the file. Nothing was saved.');
    } finally {
      if (mounted) _view.finish();
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _buildTransfer(context, ref.watch(transferFlowPresentation)),
    ),
  );

  Widget _buildTransfer(BuildContext context, TransferFlowView view) => Column(
    children: [
      if (view.message.isNotEmpty)
        ContentWidth(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: OtpNotice(
              message: view.message,
              severity: view.message == inviteHint
                  ? OtpNoticeSeverity.info
                  : OtpNoticeSeverity.error,
              dismiss: OtpNoticeDismiss.manual,
            ),
          ),
        ),
      Expanded(
        child: TransferCodesPage(
          onScanImport: scan,
          importBusy: view.busy,
          onExport: flow.exportPage == null
              ? null
              : () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => flow.exportPage!),
                ),
          onImportFile: flow.readFile == null ? null : file,
        ),
      ),
    ],
  );
}
