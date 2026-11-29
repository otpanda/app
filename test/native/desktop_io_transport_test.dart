import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/android_adapters.dart'
    show androidJsonPost, ioRealtimeConnector;
import 'package:otpanda_client/native/desktop/desktop_custody.dart';
import 'package:otpanda_client/native/desktop/desktop_files.dart';
import 'package:otpanda_client/native/desktop/desktop_native_auth.dart';
import 'package:otpanda_client/native/desktop/software_key_backend.dart';
import 'package:otpanda_client/native/native_phone_requester.dart';

/// Qualification run, not a unit test. It needs a server at IO_QUAL_ORIGIN and
/// a controlling "owner phone" that reads/writes IO_QUAL_IPC files (see the
/// harness). Skipped otherwise. REAL here: the production androidJsonPost and
/// ioRealtimeConnector (dart:io HttpClient and WebSocket), the real requester,
/// DesktopNativeAuth and DesktopCustody with a real P-256 software key.
/// SYNTHETIC: the secret vault is in memory.
class MemVault implements DesktopSecretVault {
  final m = <String, Uint8List>{};
  @override
  Future<Uint8List?> read(String n) async => m[n];
  @override
  Future<void> write(String n, Uint8List v) async =>
      m[n] = Uint8List.fromList(v);
  @override
  Future<void> delete(String n) async => m.remove(n);
}

void main() {
  final origin = Platform.environment['IO_QUAL_ORIGIN'];
  final ipc = Platform.environment['IO_QUAL_IPC'];
  test(
    'real IO transport: phone request, wait WebSocket, claim, desktop renew and logout',
    () async {
      HttpOverrides.global = null;
      final dir = await Directory.systemTemp.createTemp('ioq');
      final vault = MemVault();
      final custody = DesktopCustody(
        backend: SecretVaultKeyBackend(vault, 'memory (synthetic)'),
        vault: vault,
        state: FileStateCell(dir, 'custody.json'),
      );
      final post = androidJsonPost(origin!);
      final posts = <String>[];
      Future<({int status, Map<String, dynamic>? body})> logged(
        String p,
        Map<String, dynamic> b,
      ) {
        posts.add(p);
        return post(p, b);
      }

      final requester = NativePhoneRequester(
        post: logged,
        key: custody.phoneKey,
        custody: custody.phoneCustody,
        deviceStore: custody.store,
        adopt: custody.adoptPhone,
        clientKind: 'desktop',
      );
      final req = await requester.start();
      File('$ipc/qr.json').writeAsStringSync(jsonEncode({'qr': req.qr}));

      final events = <String>[];
      final approved = Completer<void>();
      var wrote = false;
      final connector = ioRealtimeConnector(
        Uri.parse(origin)
            .replace(scheme: 'ws', path: '/auth/phone-signin/wait'),
      );
      var sockets = 0;
      final stop = requester.watch(
        connect: (p) {
          sockets++;
          return connector(p);
        },
        changed: (state, value) {
          events.add(state);
          if (value?.number != null && !wrote) {
            wrote = true;
            File('$ipc/number.json')
                .writeAsStringSync(jsonEncode({'number': value!.number}));
          }
          if (state == 'approved' && !approved.isCompleted) {
            approved.complete();
          }
        },
      );
      await approved.future.timeout(const Duration(seconds: 90));
      stop();
      final session = await requester.claim();
      expect(await custody.store.readDeviceId(), session.deviceId);
      final adoptedKey = await custody.keystore.ensureKey();
      expect(adoptedKey.length, 65);

      final auth = DesktopNativeAuth(
        post: logged,
        keystore: custody.keystore,
        store: custody.store,
        apiOrigin: origin,
      );
      final renewed = await auth.renew();
      expect(renewed?.deviceId, session.deviceId);
      expect(renewed?.access, isNot(session.access));
      await auth.logout();
      expect(await custody.store.readDeviceId(), isNull);
      final again = await auth.renew();
      expect(again, isNull, reason: 'signed out: nothing stored');

      File('$ipc/result.json').writeAsStringSync(
        jsonEncode({
          'events': events,
          'sockets': sockets,
          'posts': posts,
          'protection': 'unavailable after logout',
        }),
      );
      expect(events, contains('pending'));
      expect(events.last, 'approved');
      expect(
        sockets,
        Platform.environment['SCENARIO'] == 'drop'
            ? greaterThanOrEqualTo(2)
            : 1,
      );
      expect(posts.where((p) => p.contains('/auth/native')), isEmpty);
    },
    skip: origin == null || ipc == null
        ? 'needs IO_QUAL_ORIGIN and IO_QUAL_IPC (qualification harness)'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
