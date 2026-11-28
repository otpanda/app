import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/transfer/native_export_flow.dart';

void main() {
  test(
    'fresh session binds native device, not an export begin reply',
    () async {
      final identity = await readNativeExportIdentity(
        deviceId: 'device',
        current: () async => true,
        now: () => 100,
        readSession: () async => (
          status: 200,
          body: jsonEncode({'ownerId': 'owner', 'expiresAt': 101}),
        ),
      );
      expect(identity?.ownerId, 'owner');
      expect(identity?.deviceId, 'device');
    },
  );
  test(
    'expired, malformed and conflicting device sessions are refused',
    () async {
      for (final body in [
        {'ownerId': 'owner', 'expiresAt': 100},
        {'ownerId': '', 'expiresAt': 101},
        {'ownerId': 'owner', 'expiresAt': 101, 'deviceId': 'other'},
      ]) {
        expect(
          await readNativeExportIdentity(
            deviceId: 'device',
            current: () async => true,
            now: () => 100,
            readSession: () async => (status: 200, body: jsonEncode(body)),
          ),
          isNull,
        );
      }
    },
  );
  test('identity/lock change during session request drops reply', () async {
    var current = true;
    expect(
      await readNativeExportIdentity(
        deviceId: 'device',
        current: () async => current,
        now: () => 100,
        readSession: () async {
          current = false;
          return (
            status: 200,
            body: jsonEncode({'ownerId': 'owner', 'expiresAt': 101}),
          );
        },
      ),
      isNull,
    );
  });
}
