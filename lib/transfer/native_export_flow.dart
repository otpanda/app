import 'dart:convert';
import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../native/native_device_routes.dart' show DevicePost;
import '../native/native_passkey.dart';
import 'export_catalogue.dart';
import 'export_pages.dart' show ExportFileSaver, ExportFileSaverLive;
import 'export_selection_page.dart';
import 'export_transport.dart';
import 'sealed_export_source.dart';

/// A root-owned, identity/lock/foreground-bound native export composition.
/// The root supplies the exact device captured before the first await. A fresh
/// authenticated session read after begin supplies the owner, never begin's
/// claimed owner. No bearer or plaintext seed is stored by this component.
class NativeExportFlow extends StatelessWidget {
  const NativeExportFlow({
    super.key,
    required this.deviceId,
    required this.current,
    required this.readSession,
    required this.post,
    required this.passkeys,
    this.saveFile,
    this.saveFileLive,
  });
  final String deviceId;
  final Future<bool> Function() current;
  final Future<({int status, String body})> Function() readSession;
  final DevicePost post;
  final PasskeyAssertionSource passkeys;
  final ExportFileSaver? saveFile;
  final ExportFileSaverLive? saveFileLive;

  @override
  Widget build(BuildContext context) {
    final transport = PasskeyExportTransport(
      post: post,
      passkeys: passkeys,
      current: current,
      identity: () => readNativeExportIdentity(
        deviceId: deviceId,
        current: current,
        readSession: readSession,
      ),
    );
    return Scaffold(
      body: ExportSelectionPage(
        saveFailureText: 'Save was cancelled or could not be confirmed. Check the chosen folder for an empty or partial file before trying again.',
        loadCandidates: () => loadExportCatalogue((body) async {
          if (!await current()) throw StateError('Export session changed');
          final result = await post('/v1/manage/totp/export-list', body);
          if (!await current() || result.status != 200 || result.body == null) {
            throw StateError('Export list unavailable');
          }
          return result.body!;
        }),
        makeSource: (ids) => SealedSeedExportSource(transport, entryIds: ids),
        saveFile: saveFile == null
            ? null
            : (name, text) async {
                if (!await current()) return false;
                return saveFile!(name, text);
              },
        saveFileLive: saveFileLive == null
            ? null
            : (name, text, live) async {
                if (!live() || !await current()) return false;
                return saveFileLive!(name, text, live);
              },
        newUuid: () {
          final random = Random.secure();
          final bytes = List.generate(16, (_) => random.nextInt(256));
          bytes[6] = (bytes[6] & 15) | 64;
          bytes[8] = (bytes[8] & 63) | 128;
          final hex = bytes
              .map((b) => b.toRadixString(16).padLeft(2, '0'))
              .join();
          return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
        },
      ),
    );
  }
}

Future<ExportIdentity?> readNativeExportIdentity({
  required String deviceId,
  required Future<bool> Function() current,
  required Future<({int status, String body})> Function() readSession,
  int Function()? now,
}) async {
  if (!await current()) return null;
  final result = await readSession();
  if (!await current() || result.status != 200) return null;
  try {
    final body = jsonDecode(result.body);
    if (body is! Map ||
        body['ownerId'] is! String ||
        !RegExp(r'^[A-Za-z0-9._-]{1,256}$').hasMatch(body['ownerId']) ||
        body['expiresAt'] is! int ||
        body['expiresAt'] <=
            (now?.call() ?? DateTime.now().millisecondsSinceEpoch) ||
        (body.containsKey('deviceId') && body['deviceId'] != deviceId)) {
      return null;
    }
    return ExportIdentity.native(ownerId: body['ownerId'], deviceId: deviceId);
  } on FormatException {
    return null;
  }
}
