import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../../import_recovery_journal.dart';
import '../../transfer/android_import_picker.dart'
    show ImportPickerError, ImportPickerException;
import '../../transfer/export_pages.dart' show ExportSaveUnavailable;
import '../desktop_platform.dart';
import '../native_auth.dart';
import '../native_passkey.dart';
import '../native_phone_requester.dart' show PhoneRequestCustody;
import 'desktop_custody.dart';
import 'desktop_custody_factory.dart';
import 'desktop_files.dart';

const _unsupported = NativeAuthException('platform_unsupported');

final class _NoBrowser implements BrowserHandoff {
  const _NoBrowser();
  @override
  Future<Uri?> run(Uri url) => Future.error(_unsupported);
}

final class _NoPasskeys implements PasskeyAssertionSource {
  const _NoPasskeys();
  @override
  bool get available => false;
  @override
  Future<String?> get(String requestJson) => Future.error(_unsupported);
}

/// A desktop platform backed by real OS custody. It is the keystore, device
/// store, phone-request custody and durable import journal. It is NOT sign-in
/// capable: [authReady] stays false (the root owns that decision), the browser
/// handoff, passkeys, file picker and save dialog all fail closed.
final class CustodyDesktopPlatform
    implements DesktopPlatform, DesktopPhoneCustody {
  CustodyDesktopPlatform(this.os, this.custody, this.importJournal);

  @override
  final DesktopOs os;
  final DesktopCustody custody;
  @override
  final ImportJournal importJournal;

  /// Opens custody under [parent] (default: path_provider's per-user
  /// application support directory). Returns [UnsupportedDesktopPlatform]
  /// when the directory or custody self-test is unavailable: no degraded mode.
  /// [onUnavailable] receives the reason (a short kind, never key material).
  static Future<DesktopPlatform> open(
    DesktopOs os, {
    Future<Directory> Function()? parent,
    void Function(String reason)? onUnavailable,
  }) async {
    try {
      final dir = await (parent ?? getApplicationSupportDirectory)();
      final a = await openDesktopCustody(os, dir);
      final c = a.custody;
      if (c == null) {
        onUnavailable?.call(a.reason ?? 'unavailable');
        return UnsupportedDesktopPlatform(os);
      }
      final journalCell = FileStateCell(
        Directory(
          '${dir.path}${Platform.pathSeparator}otpanda-desktop-custody',
        ),
        'import-journal-v1.json',
      );
      return CustodyDesktopPlatform(os, c, FileImportJournal(journalCell));
    } catch (e) {
      onUnavailable?.call(e.runtimeType.toString());
      return UnsupportedDesktopPlatform(os);
    }
  }

  @override
  bool get authReady => false;
  @override
  NativeKeystore get keystore => custody.keystore;
  @override
  NativeSecureStore get store => custody.store;
  @override
  BrowserHandoff get browser => const _NoBrowser();
  @override
  RecognitionStore? get recognition => null;
  @override
  PasskeyAssertionSource get passkeys => const _NoPasskeys();
  @override
  Future<String?> deviceLabel() async => null;
  @override
  Future<String?> pickImportFile() =>
      Future.error(const ImportPickerException(ImportPickerError.unavailable));
  @override
  Future<bool> saveExportFile(String name, String text) =>
      Future.error(const ExportSaveUnavailable());

  @override
  PhoneRequestCustody get phoneCustody => custody.phoneCustody;
  @override
  NativeKeystore get phoneKey => custody.phoneKey;
  @override
  Future<void> adoptPhone(String id, Uint8List expectedPublic) =>
      custody.adoptPhone(id, expectedPublic);
  @override
  Future<DesktopKeyProtection> protection() => custody.protection();
}
