import '../codes_frequency.dart';

import 'encrypted_workspace_database.dart';
import 'native_workspace_snapshot.dart';

/// Typed bridge between last-known UI data and the encrypted transaction.
/// Does not own session auth, key creation, epochs or NativeSeedCustody.
final class NativeWorkspaceCache {
  NativeWorkspaceCache(this.database);
  final EncryptedWorkspaceDatabase database;
  void save(NativeWorkspaceSnapshot snapshot) {
    if (snapshot.ownerId != database.owner ||
        snapshot.installId != database.install ||
        snapshot.epoch != database.epoch) {
      throw const WorkspaceDatabaseException(
        WorkspaceDatabaseError.scopeMismatch,
      );
    }
    database.transaction(
      () => database.put('snapshot', 'ui', snapshot.toJson()),
    );
  }

  NativeWorkspaceSnapshot? read() {
    final value = database.read('snapshot', 'ui');
    if (value == null) return null;
    final snapshot = NativeWorkspaceSnapshot.fromJson(value);
    if (snapshot.ownerId != database.owner ||
        snapshot.installId != database.install ||
        snapshot.epoch != database.epoch) {
      throw const WorkspaceDatabaseException(
        WorkspaceDatabaseError.scopeMismatch,
      );
    }
    return snapshot;
  }

  // The same encrypted owner/install/epoch database as the UI snapshot.
  // Profile records are cleared at epoch rollover, never replayed as edits.
  Map<String, double>? readCodesFrequency() {
    final row = database.read('profile', 'codes-frequency');
    if (row == null) return null;
    if (row.length != 2 || row['version'] != 1) {
      throw const FormatException('Invalid cached Codes ranking');
    }
    return parseCodesFrequency(row['ranking']);
  }

  void saveCodesFrequency(Map<String, double> scores) {
    final rows = encodeCodesFrequency(scores);
    parseCodesFrequency(rows);
    database.transaction(
      () => database.put('profile', 'codes-frequency', {
        'version': 1,
        'ranking': rows,
      }),
    );
  }

  @override
  String toString() => 'NativeWorkspaceCache(redacted)';
}
