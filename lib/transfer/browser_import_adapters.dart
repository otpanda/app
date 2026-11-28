import 'export_routes.dart';

import 'dart:convert';

import '../browser_session_contract.dart';
import '../import_recovery_journal.dart';
import '../native/native_passkey.dart';
import 'transfer_routes.dart';

class BrowserImportJournal implements ImportJournal, ImportResultNoticeJournal {
  BrowserImportJournal(this.bridge);
  final BrowserImportBridge bridge;
  @override
  Future<String?> readNotice(String ownerId) =>
      bridge.importJournal('notice', ownerId, '');
  @override
  Future<void> dismissNotice(String ownerId, String expected) async {
    await bridge.importJournal('dismissNotice', ownerId, expected);
  }

  @override
  Future<ImportAttempt?> read() async {
    final raw = await bridge.importJournal('read', '', '');
    if (raw == null) return null;
    final value = ImportAttempt.decode(raw);
    if (value == null) {
      throw const FormatException('Import recovery unavailable');
    }
    return value;
  }

  @override
  Future<bool> claim(ImportAttempt value) async =>
      await bridge.importJournal('claim', '', value.encode()) == 'true';
  @override
  Future<bool> replace(ImportAttempt expected, ImportAttempt terminal) async =>
      await bridge.importJournal(
        'replace',
        expected.encode(),
        terminal.encode(),
      ) ==
      'true';
  @override
  Future<bool> clear(ImportAttempt expected) async =>
      await bridge.importJournal('clear', expected.encode(), '') == 'true';
}

class BrowserImportPasskeys implements PasskeyAssertionSource {
  BrowserImportPasskeys(this.bridge, this.epoch);
  final BrowserImportBridge bridge;
  final int epoch;
  @override
  bool get available => bridge.importAvailable && bridge.importEpoch == epoch;
  @override
  Future<String?> get(String requestJson) async {
    if (!available) {
      throw StateError('Import session changed');
    }
    final r = await bridge.importProve(requestJson, epoch);
    if (!available) {
      throw StateError('Import session changed');
    }
    return r;
  }
}

Future<({int status, Map<String, dynamic>? body})> browserImportPost(
  BrowserImportBridge bridge,
  int epoch,
  String path,
  Map<String, dynamic> body,
) async {
  if (!transferRequestAllowed(path, body)) {
    throw StateError('Import request refused');
  }
  if (!bridge.importAvailable || bridge.importEpoch != epoch) {
    throw StateError('Import session changed');
  }
  final r = await bridge.importPost(path, jsonEncode(body), epoch);
  if (!bridge.importAvailable || bridge.importEpoch != epoch) {
    throw StateError('Import session changed');
  }
  final parsed = jsonDecode(r.body);
  return (
    status: r.status,
    body: parsed is Map<String, dynamic> ? parsed : null,
  );
}

Future<({int status, Map<String, dynamic>? body})> browserExportPost(
  BrowserImportBridge bridge,
  int epoch,
  String path,
  Map<String, dynamic> body,
) async {
  if (!exportRequestAllowed(path, body)) {
    throw StateError('Export request refused');
  }
  if (!bridge.importAvailable || bridge.importEpoch != epoch) {
    throw StateError('Export session changed');
  }
  final r = await bridge.exportPost(path, jsonEncode(body), epoch);
  if (!bridge.importAvailable || bridge.importEpoch != epoch) {
    throw StateError('Export session changed');
  }
  final decoded = jsonDecode(r.body);
  return (
    status: r.status,
    body: decoded is Map<String, dynamic> ? decoded : null,
  );
}
