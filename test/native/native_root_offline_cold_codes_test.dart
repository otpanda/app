import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_root_io.dart';
import 'package:otpanda_client/native/native_session.dart';
import 'package:otpanda_client/offline_totp/encrypted_workspace_database.dart';
import 'package:otpanda_client/offline_totp/native_workspace_cache.dart';
import 'package:otpanda_client/offline_totp/native_workspace_snapshot.dart';
import 'package:otpanda_client/session_contract.dart';

class _Keys implements NativeKeystore {
  @override
  Future<Uint8List> signDer(Uint8List message, {bool pending = false}) async =>
      Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
  @override
  Future<bool> hasPendingKey() async => false;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Store implements NativeSecureStore {
  @override
  Future<String?> readDeviceId() async => 'DEV';
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Browser implements BrowserHandoff {
  @override
  Future<Uri?> run(Uri url) async => null;
}

class _Google implements GoogleIdTokenSource {
  @override
  bool get available => false;
  @override
  Future<String?> idToken({required String nonce}) async => null;
}

void main() {
  setUpAll(() async {
    final font = FontLoader('Figtree')
      ..addFont(
        File('assets/fonts/Figtree-400.ttf')
            .readAsBytes()
            .then(ByteData.sublistView),
      );
    await font.load();
  });

  testWidgets(
    'cold offline root reads its admitted workspace only while unlocked',
    (t) async {
      const owner = 'synthetic-owner';
      const install = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
      const entry = 'synthetic-entry';
      final dir = Directory.systemTemp.createTempSync('otpanda-offline-root-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/workspace.db';
      Uint8List key() => Uint8List.fromList(List.filled(32, 19));
      final db = EncryptedWorkspaceDatabase.open(
        path: path,
        key: key(),
        owner: owner,
        install: install,
        epoch: 0,
        allowCreate: true,
      );
      NativeWorkspaceCache(db).save(
        NativeWorkspaceSnapshot(
          ownerId: owner,
          installId: install,
          epoch: 0,
          savedAtMs: DateTime.now().millisecondsSinceEpoch,
          entries: const [
            ManagedEntry(entry, 'Synthetic service', '', true, true),
          ],
          codes: const [],
          sources: const [],
          unassigned: const [],
        ),
      );
      db.close();

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      void native(String name, Future<Object?> Function(MethodCall) handler) {
        final channel = MethodChannel('app.otpanda/$name');
        messenger.setMockMethodCallHandler(channel, handler);
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }

      for (final name in ['google', 'passkey', 'native', 'app-lock']) {
        native(name, (_) async => false);
      }
      var otherWorkspace = false;
      native(
        'workspace-admission',
        (call) async => call.method == 'discover'
            ? {
                'status': 'ready',
                'createAllowed': false,
                'reason': null,
                'scope': {
                  'owner': owner,
                  'install': install,
                  'epoch': 0,
                  'namespace': 'fixture',
                  'path': otherWorkspace ? '$path.other' : path,
                },
              }
            : throw StateError('Unexpected workspace mutation'),
      );
      native(
        'wrapping-key',
        (call) async => call.method == 'wrappingKeyRead'
            ? {'key': key()}
            : throw StateError('Unexpected wrapping-key mutation'),
      );
      var nativeGenerations = 0;
      native('seed-custody', (call) async {
        switch (call.method) {
          case 'readCatalog':
            return {
              'enabled': true,
              'epoch': 0,
              'pendingPurge': [],
              'entries': [
                {
                  'entry': entry,
                  'seedVersion': 1,
                  'epoch': 0,
                  'algorithm': 'sha1',
                  'digits': 6,
                  'periodSeconds': 30,
                  'protection': 'fixture',
                  'floor': 1,
                  'minAcceptedVersion': 1,
                },
              ],
            };
          case 'generateBatch':
            nativeGenerations++;
            return [
              for (final item in (call.arguments as Map)['items'] as List)
                {
                  'entry': item['entry'],
                  'unixSeconds': item['unixSeconds'],
                  'code': '123456',
                },
            ];
          default:
            throw MissingPluginException(call.method);
        }
      });
      final session = NativeSessionController(
        NativeAuth(
          post: (path, _) async => switch (path) {
            '/auth/native/challenge' => (
              status: 200,
              body: <String, dynamic>{
                'device_id': 'DEV',
                'nonce': 'n',
                'expires_at': 5,
              },
            ),
            '/auth/native/renew' => (status: 503, body: null),
            _ => throw StateError('Unexpected auth network path $path'),
          },
          keystore: _Keys(),
          browser: _Browser(),
          google: _Google(),
          store: _Store(),
          apiOrigin: 'https://example.invalid',
          launchUrl: (_, _) => Uri.parse('https://example.invalid'),
        ),
        scheduleRetry: (_, _) => () {},
      );
      addTearDown(session.dispose);
      var bearerCalls = 0;
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pumpWidget(
        buildAndroidNativeRootForTest(
          session: session,
          request: (_, _, {body, query, required bearer}) async {
            bearerCalls++;
            return const SessionResponse(503, '{}');
          },
        ),
      );
      for (var i = 0; i < 15; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(session.phase, NativeSessionPhase.offline);
      expect(session.session, isNull);
      expect(find.text('Synthetic service'), findsOneWidget);
      final read = t
          .widget<BrowserAccountPage>(find.byType(BrowserAccountPage))
          .localWorkspaceCodes!;
      final result = await read(owner);
      expect(result?.codes.map((item) => item.entryId), [entry]);
      expect(result?.current(), isTrue);
      final before = nativeGenerations;
      expect(await read('different-owner'), isNull);
      expect(nativeGenerations, before);
      otherWorkspace = true;
      expect(await read(owner), isNull);
      expect(nativeGenerations, before);
      expect(result?.current(), isFalse);
      otherWorkspace = false;
      final restored = await read(owner);
      expect(restored?.current(), isTrue);
      final beforeBackground = nativeGenerations;
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        t.binding.handleAppLifecycleStateChanged(state);
      }
      await t.pump();
      expect(await read(owner), isNull);
      expect(nativeGenerations, beforeBackground);
      expect(restored?.current(), isFalse);
      expect(bearerCalls, 0);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
