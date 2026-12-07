import 'dart:io';
import 'dart:typed_data';

import 'package:otpanda_client/offline_totp/durable_workspace_edits.dart';
import 'package:otpanda_client/offline_totp/durable_workspace_sync_store.dart';
import 'package:otpanda_client/offline_totp/encrypted_workspace_database.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/offline_totp/workspace_edit_journal.dart';
import 'package:otpanda_client/session_contract.dart';

final testKey = Uint8List.fromList(List.filled(32, 51));

EncryptedWorkspaceDatabase openDb(
  String path, {
  bool create = true,
  int epoch = 2,
  String owner = 'owner',
}) => EncryptedWorkspaceDatabase.open(
  path: path,
  key: testKey,
  owner: owner,
  install: 'install',
  epoch: epoch,
  allowCreate: create,
);

NativeWorkspaceSnapshot snapshot({String label = 'svc', int epoch = 2}) =>
    NativeWorkspaceSnapshot(
      ownerId: 'owner',
      installId: 'install',
      epoch: epoch,
      savedAtMs: 1,
      entries: [ManagedEntry('e1', label, 'acct', true)],
      codes: const [],
      sources: const [],
      unassigned: const [],
    );

WorkspaceEdit edit(
  String field,
  Object value,
  int at, {
  String device = 'dev1',
  String op = 'op1',
  String entry = 'e1',
}) => WorkspaceEdit(
  ownerId: 'owner',
  entryId: entry,
  incarnation: 'i1',
  field: field,
  value: value,
  stamp: EditStamp(at, device, op),
);

DurableWorkspaceSyncStore store(
  EncryptedWorkspaceDatabase db, {
  void Function(String)? crashPoint,
}) => DurableWorkspaceSyncStore(
  DurableWorkspaceEdits(db),
  crashPoint: crashPoint,
);

void killSelf() {
  // Real SIGKILL: no finally blocks, no close(), no flush by this process.
  Process.killPid(pid, ProcessSignal.sigkill);
  sleep(const Duration(seconds: 5));
}

/// Read-only helpers for assertions.
final class DurableAccess {
  static WorkspaceEditJournal journal(EncryptedWorkspaceDatabase db) =>
      DurableWorkspaceEdits(db).read();
  static String? snapshotLabel(EncryptedWorkspaceDatabase db) {
    final ui = db.read('snapshot', 'ui');
    final entries = ui?['entries'] as List?;
    return entries == null ? null : (entries.first as Map)['label'] as String?;
  }
}

/// Picks the Dart executable for the child process deliberately. Under
/// `flutter test`, [Platform.resolvedExecutable] is flutter_tester, which cannot
/// run a script. Order: OTPANDA_DART, the Dart bundled with the Flutter SDK
/// (FLUTTER_ROOT, set by the flutter tool), then `dart` on PATH. Each candidate
/// must answer `--version` as Dart; if none does, fail loudly, never skip.
String resolveDartExecutable({
  Map<String, String>? env,
  bool Function(String)? probe,
}) {
  final e = env ?? Platform.environment;
  final exe = Platform.isWindows ? 'dart.exe' : 'dart';
  final flutterRoot = e['FLUTTER_ROOT'];
  final candidates = <String>[
    if ((e['OTPANDA_DART'] ?? '').isNotEmpty) e['OTPANDA_DART']!,
    if (flutterRoot != null && flutterRoot.isNotEmpty)
      [flutterRoot, 'bin', 'cache', 'dart-sdk', 'bin', exe].join(
        Platform.pathSeparator,
      ),
    exe,
  ];
  bool isDart(String c) {
    try {
      final r = Process.runSync(c, const ['--version']);
      return r.exitCode == 0 &&
          '${r.stdout}${r.stderr}'.contains('Dart SDK version');
    } on ProcessException {
      return false;
    }
  }

  for (final c in candidates) {
    if ((probe ?? isDart)(c)) return c;
  }
  throw StateError(
    'No Dart executable for the process-death tests. Tried: $candidates. '
    'Set OTPANDA_DART to a dart binary.',
  );
}
