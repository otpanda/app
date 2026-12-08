import '../offline_totp/otp_account.dart';
import 'import_review.dart';

/// Saves a reviewed import on this device while the server cannot be reached.
/// The whole selection is kept or none of it: [add] is the offline workspace's
/// all-or-none add, which also queues the upload for when the server answers.
final class OfflineImportSaver implements ImportSaver {
  OfflineImportSaver({required this.add});
  final Future<bool> Function(List<OtpAccount> accounts) add;
  static const maxKeys = 200;

  @override
  bool get atomic => true;

  @override
  Future<ImportSaveOutcome> save(List<OtpAccount> accounts) async {
    if (accounts.isEmpty || accounts.length > maxKeys) {
      return ImportSaveOutcome.notSaved;
    }
    try {
      return await add(accounts)
          ? ImportSaveOutcome.saved
          : ImportSaveOutcome.notSaved;
    } catch (_) {
      return ImportSaveOutcome.notSaved;
    }
  }
}
