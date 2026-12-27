import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

enum WorkspaceDatabaseError {
  unavailable,
  lockedOrCorrupt,
  scopeMismatch,
  missing,
}

final class WorkspaceDatabaseException implements Exception {
  const WorkspaceDatabaseException(this.error);
  final WorkspaceDatabaseError error;
  @override
  String toString() => 'WorkspaceDatabaseException(${error.name})';
}

/// SQLCipher transaction boundary for native cached UI and durable edit state.
/// No key generation, key replacement, reset, network or custody authorization.
/// Caller must admit the durable install/owner/epoch before [open]. Seeds remain
/// in NativeSeedCustody, never this cache. All SQLite failures preserve the file.
final class EncryptedWorkspaceDatabase {
  EncryptedWorkspaceDatabase._(this._db, this.owner, this.install, this.epoch);
  final Database _db;
  final String owner, install;
  final int epoch;
  bool _closed = false;
  bool get closed => _closed;
  bool _inTransaction = false;

  static EncryptedWorkspaceDatabase open({
    required String path,
    required Uint8List key,
    required String owner,
    required String install,
    required int epoch,
    required bool allowCreate,
  }) {
    if (key.length != 32 ||
        owner.isEmpty ||
        install.isEmpty ||
        epoch < 0 ||
        owner.length > 256 ||
        install.length > 256) {
      throw const WorkspaceDatabaseException(
        WorkspaceDatabaseError.scopeMismatch,
      );
    }
    final existed = File(path).existsSync();
    if (!allowCreate && !existed) {
      throw const WorkspaceDatabaseException(WorkspaceDatabaseError.missing);
    }
    Database? db;
    try {
      db = sqlite3.open(
        path,
        mode: allowCreate ? OpenMode.readWriteCreate : OpenMode.readWrite,
      );
      // Production checks, never assertions. Ordinary SQLite ignores key pragma.
      if (db.select('PRAGMA cipher_version').isEmpty) {
        throw const WorkspaceDatabaseException(
          WorkspaceDatabaseError.unavailable,
        );
      }
      final hex = key.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      db.execute('PRAGMA key = "x\'$hex\'"');
      db.execute('PRAGMA temp_store=MEMORY');
      db.execute('PRAGMA synchronous=FULL');
      db.execute('PRAGMA foreign_keys=ON');
      db.execute('PRAGMA busy_timeout=5000');
      if (db.select('PRAGMA temp_store').single.values.single != 2 ||
          db.select('PRAGMA synchronous').single.values.single != 2) {
        throw const WorkspaceDatabaseException(
          WorkspaceDatabaseError.unavailable,
        );
      }
      // Authenticate existing database before migrations or any writes.
      final tables = db.select(
        "SELECT name FROM sqlite_master WHERE type='table'",
      );
      final version = db.select('PRAGMA user_version').single.values.single;
      if (tables.isEmpty && version == 0 && allowCreate && !existed) {
        db.execute('BEGIN IMMEDIATE');
        try {
          db.execute(
            'CREATE TABLE workspace_scope (one INTEGER PRIMARY KEY CHECK(one=1), owner TEXT NOT NULL, install TEXT NOT NULL, epoch INTEGER NOT NULL)',
          );
          db.execute('INSERT INTO workspace_scope VALUES(1,?,?,?)', [
            owner,
            install,
            epoch,
          ]);
          db.execute(
            'CREATE TABLE workspace_records (kind TEXT NOT NULL, id TEXT NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(kind,id)) WITHOUT ROWID',
          );
          db.execute('PRAGMA user_version=1');
          db.execute('COMMIT');
        } catch (_) {
          db.execute('ROLLBACK');
          rethrow;
        }
      } else if (version != 1) {
        throw const WorkspaceDatabaseException(
          WorkspaceDatabaseError.lockedOrCorrupt,
        );
      }
      final scope = db.select(
        'SELECT owner,install,epoch FROM workspace_scope WHERE one=1',
      );
      if (scope.length != 1 ||
          scope.single['owner'] != owner ||
          scope.single['install'] != install ||
          scope.single['epoch'] != epoch) {
        throw const WorkspaceDatabaseException(
          WorkspaceDatabaseError.scopeMismatch,
        );
      }
      return EncryptedWorkspaceDatabase._(db, owner, install, epoch);
    } on WorkspaceDatabaseException {
      db?.close();
      rethrow;
    } catch (_) {
      db?.close();
      throw const WorkspaceDatabaseException(
        WorkspaceDatabaseError.lockedOrCorrupt,
      );
    }
  }

  static const _kinds = {
    'snapshot',
    'edit',
    'deletionFloor',
    'settings',
    'profile',
    'syncState',
    'organizationIntent',
    'entryDelete',
    'entryRestore',
    pendingAddKind,
  };

  /// The one kind allowed to hold a key: a TOTP key added offline that the
  /// server has not confirmed yet. Strict schema, see [checkPendingAddPayload].
  static const pendingAddKind = 'pendingAdd';
  void _ready() {
    if (_closed) {
      throw const WorkspaceDatabaseException(
        WorkspaceDatabaseError.unavailable,
      );
    }
  }

  static void _record(String kind, String id) {
    if (!_kinds.contains(kind) || id.isEmpty || id.length > 256) {
      throw const FormatException('Invalid workspace record');
    }
  }

  /// Synchronous callback cannot outlive transaction ownership. Any exception
  /// rolls back snapshot, pending edits and deletion floors as one commit.
  T transaction<T>(T Function() action) {
    _ready();
    if (action is Future Function()) {
      throw StateError('Async workspace transaction');
    }
    if (_inTransaction) throw StateError('Nested workspace transaction');
    _db.execute('BEGIN IMMEDIATE');
    _inTransaction = true;
    try {
      final result = action();
      if (result is Future) throw StateError('Async workspace transaction');
      _db.execute('COMMIT');
      return result;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    } finally {
      _inTransaction = false;
    }
  }

  static const rolloverRecord = 'epoch-rollover';
  static const _automaticReasons = {
    'revoked',
    'generation_changed',
    'key_lost',
  };

  /// Advance only the exact admitted database after native authorizes fresh
  /// enrollment. Keep preserves queued records and freezes pending key adds
  /// for upload only. Discard applies the already-durable native choice.
  /// Do not use this connection for further operations after the commit.
  void advanceRetiredEpoch({
    required int next,
    required bool discard,
    String? automaticReason,
  }) {
    _ready();
    if (next != epoch + 1 ||
        _inTransaction ||
        (automaticReason != null &&
            (discard || !_automaticReasons.contains(automaticReason)))) {
      throw const WorkspaceDatabaseException(
        WorkspaceDatabaseError.scopeMismatch,
      );
    }
    _db.execute('PRAGMA secure_delete=ON');
    transaction(() {
      final pending = records(pendingAddKind).keys.toList()..sort();
      if (pending.length > 500) {
        throw const FormatException('Invalid retired queue');
      }
      if (discard) {
        final edits = records('edit');
        for (final e in edits.entries) {
          final pending = e.value['pending'];
          if (pending is! bool) {
            throw const FormatException('Invalid saved edit');
          }
          if (pending) {
            _db.execute(
              "DELETE FROM workspace_records WHERE kind='edit' AND id=?",
              [e.key],
            );
          }
        }
        _db.execute(
          "DELETE FROM workspace_records WHERE kind IN ('pendingAdd','organizationIntent')",
        );
      }
      // No old code digits, snapshots, identities or optimistic projection
      // can be hydrated as fresh; bootstrap rebuilds from the live account.
      _db.execute(
        "DELETE FROM workspace_records WHERE kind IN ('snapshot','profile') OR (kind='syncState' AND id IN ('bootstrap','organization','organization-optimistic'))",
      );
      put('settings', rolloverRecord, {
        'previous': epoch,
        'next': next,
        'discard': discard,
        'uploadOnly': discard ? <String>[] : pending,
        'automaticReason': ?automaticReason,
      });
      _db.execute(
        'UPDATE workspace_scope SET epoch=? WHERE one=1 AND owner=? AND install=? AND epoch=?',
        [next, owner, install, epoch],
      );
      if (_db.updatedRows != 1) {
        throw const WorkspaceDatabaseException(
          WorkspaceDatabaseError.scopeMismatch,
        );
      }
    });
  }

  /// Strict durable freeze marker. Bad metadata must not be treated as an
  /// empty set, because that would allow reprovisioning an upload-only key.
  Set<String> rolloverUploadOnly({
    int? previous,
    bool? discard,
    String? automaticReason,
  }) {
    final row = read('settings', rolloverRecord);
    if (row == null && previous == null) return const {};
    final ids = row?['uploadOnly'];
    final reason = row?['automaticReason'];
    if (row == null ||
        row.length != (reason == null ? 4 : 5) ||
        (reason != null &&
            (!_automaticReasons.contains(reason) || row['discard'] != false)) ||
        (previous != null && reason != automaticReason) ||
        row['previous'] is! int ||
        row['previous'] != epoch - 1 ||
        row['next'] != epoch ||
        row['discard'] is! bool ||
        (previous != null && row['previous'] != previous) ||
        (discard != null && row['discard'] != discard) ||
        ids is! List ||
        ids.length > 500 ||
        ids.any(
          (v) =>
              v is! String ||
              !RegExp(r'^local-[A-Za-z0-9_-]{16,64}$').hasMatch(v),
        ) ||
        ids.toSet().length != ids.length ||
        (row['discard'] == true && ids.isNotEmpty)) {
      throw const FormatException('Invalid retired queue proof');
    }
    return Set.unmodifiable(ids.cast<String>());
  }

  /// Writes require an outer transaction to prevent a caller accidentally
  /// committing the UI change without its journal/floor record.
  void put(String kind, String id, Map<String, Object?> payload) {
    _ready();
    _record(kind, id);
    if (!_inTransaction) throw StateError('Workspace transaction required');
    kind == pendingAddKind
        ? checkPendingAddPayload(payload, id)
        : _checkPayload(payload);
    final encoded = jsonEncode(payload);
    if (encoded.length > 4 * 1024 * 1024) {
      throw const FormatException('Workspace record too large');
    }
    _db.execute(
      'INSERT INTO workspace_records(kind,id,payload) VALUES(?,?,?) ON CONFLICT(kind,id) DO UPDATE SET payload=excluded.payload',
      [kind, id, encoded],
    );
  }

  Map<String, Object?>? read(String kind, String id) {
    _ready();
    _record(kind, id);
    final rows = _db.select(
      'SELECT payload FROM workspace_records WHERE kind=? AND id=?',
      [kind, id],
    );
    if (rows.isEmpty) return null;
    try {
      final payload = jsonDecode(rows.single['payload'] as String);
      if (payload is! Map<String, dynamic>) throw const FormatException();
      kind == pendingAddKind
          ? checkPendingAddPayload(payload, id)
          : _checkPayload(payload);
      return payload;
    } catch (_) {
      throw const WorkspaceDatabaseException(
        WorkspaceDatabaseError.lockedOrCorrupt,
      );
    }
  }

  Map<String, Map<String, Object?>> records(String kind) {
    _ready();
    if (!_kinds.contains(kind)) {
      throw const FormatException('Invalid record kind');
    }
    final ids = _db.select(
      'SELECT id FROM workspace_records WHERE kind=? ORDER BY id LIMIT 10001',
      [kind],
    );
    if (ids.length > 10000) {
      throw const WorkspaceDatabaseException(
        WorkspaceDatabaseError.lockedOrCorrupt,
      );
    }
    return Map.unmodifiable({
      for (final row in ids)
        row['id'] as String: read(kind, row['id'] as String)!,
    });
  }

  /// Count encrypted outbox rows without decrypting them for the unsynced badge.
  int organizationIntentCount() {
    _ready();
    return _db
            .select(
              "SELECT COUNT(*) AS total FROM workspace_records WHERE kind='organizationIntent'",
            )
            .single['total']
        as int;
  }

  /// Ordered page of organization intents. Unlike [records], this can scan
  /// a legitimate large draft without mistaking its outbox size for corruption.
  Map<String, Map<String, Object?>> organizationIntentPage({
    String? after,
    int limit = 512,
  }) {
    _ready();
    if (limit < 1 || limit > 512) throw ArgumentError('Invalid outbox page');
    final rows = _db.select(
      "SELECT id,payload FROM workspace_records WHERE kind='organizationIntent' AND id>? ORDER BY id LIMIT ?",
      [after ?? '', limit],
    );
    try {
      return Map.unmodifiable({
        for (final row in rows)
          row['id'] as String: _organizationPayload(row['payload'] as String),
      });
    } catch (_) {
      throw const WorkspaceDatabaseException(
        WorkspaceDatabaseError.lockedOrCorrupt,
      );
    }
  }

  static Map<String, Object?> _organizationPayload(String encoded) {
    final json = jsonDecode(encoded);
    if (json is! Map<String, Object?>) {
      throw const FormatException('Invalid outbox row');
    }
    _checkPayload(json);
    return json;
  }

  void remove(String kind, String id) {
    _ready();
    _record(kind, id);
    if (!_inTransaction) throw StateError('Workspace transaction required');
    _db.execute('DELETE FROM workspace_records WHERE kind=? AND id=?', [
      kind,
      id,
    ]);
  }

  void close() {
    if (_closed) return;
    if (_inTransaction) throw StateError('Cannot close active transaction');
    _db.close();
    _closed = true;
  }

  @override
  String toString() => 'EncryptedWorkspaceDatabase(redacted)';
}

// Defense-in-depth guard, not a substitute for typed snapshot serialization.
// Neither credentials nor seeds belong in a UI cache, even when encrypted.
// The ONE exception is the 'pendingAdd' kind (see checkPendingAddPayload): a key
// the owner added offline must wait here, encrypted, until the server confirms
// it. The owner decided this explicitly (Dec 8, app issue 440). That kind has
// its own exact schema; every other kind still rejects secret-like fields.
void _checkPayload(Object? value, [int depth = 0]) {
  if (depth > 32) throw const FormatException('Workspace payload too deep');
  if (value is Map) {
    for (final e in value.entries) {
      if (e.key is! String ||
          RegExp(
            r'(seed|secret|password|bearer|token|cookie|privatekey)',
            caseSensitive: false,
          ).hasMatch(e.key as String)) {
        throw const FormatException('Credential field forbidden in workspace');
      }
      _checkPayload(e.value, depth + 1);
    }
  } else if (value is List) {
    for (final item in value) {
      _checkPayload(item, depth + 1);
    }
  } else if (value != null &&
      value is! String &&
      value is! num &&
      value is! bool) {
    throw const FormatException('Invalid workspace payload');
  }
}

/// Exact shape of a pending add. Anything else is refused, so this kind cannot
/// become a second place that credentials leak into.
void checkPendingAddPayload(Map<String, Object?> v, String id) {
  const required = {
    'localId',
    'batchNonce',
    'admissionId',
    'account',
    'algorithm',
    'digits',
    'period',
    'secretBase32',
    'createdAtMs',
    'state',
  };
  final keys = v.keys.toSet();
  if (!keys.containsAll(required) ||
      !{...required, 'issuer', 'catalogId'}.containsAll(keys)) {
    throw const FormatException('Invalid pending add');
  }
  bool text(Object? x, RegExp r) => x is String && r.hasMatch(x);
  if (v['localId'] != id ||
      !text(v['localId'], RegExp(r'^local-[A-Za-z0-9_-]{16,64}$')) ||
      !text(v['batchNonce'], RegExp(r'^v2:[A-Za-z0-9_-]{22,61}$')) ||
      !text(v['admissionId'], RegExp(r'^[-A-Za-z0-9_]{22,64}$')) ||
      !text(v['secretBase32'], RegExp(r'^[A-Z2-7]{16,208}$')) ||
      v['account'] is! String ||
      (v['account'] as String).isEmpty ||
      (v['account'] as String).length > 254 ||
      (v.containsKey('issuer') &&
          (v['issuer'] is! String ||
              (v['issuer'] as String).isEmpty ||
              (v['issuer'] as String).length > 254)) ||
      (v.containsKey('catalogId') &&
          !text(v['catalogId'], RegExp(r'^[a-z0-9][a-z0-9._-]{0,127}$'))) ||
      !const {'sha1', 'sha256', 'sha512'}.contains(v['algorithm']) ||
      v['digits'] is! int ||
      (v['digits'] as int) < 6 ||
      (v['digits'] as int) > 10 ||
      v['period'] is! int ||
      (v['period'] as int) < 1 ||
      (v['period'] as int) > 86400 ||
      v['createdAtMs'] is! int ||
      !const {'queued', 'sent'}.contains(v['state'])) {
    throw const FormatException('Invalid pending add');
  }
}
