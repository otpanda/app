import 'dart:convert';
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
import 'package:otpanda_client/offline_totp/pending_add_store.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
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

  for (final action in [
    'codes',
    'off',
    'legacy',
    'mismatch',
    'keep',
    'discard',
    'stale',
    'report',
    'keep-restart',
    'discard-restart',
  ]) {
    testWidgets('cold offline root, admitted synthetic workspace: $action', (
      t,
    ) async {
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
      final hasPending = {
        'keep',
        'discard',
        'keep-restart',
        'discard-restart',
      }.contains(action);
      if (hasPending) {
        PendingAddStore(db).addBatch([
          PendingAdd.fromAccount(
            OtpAccount(
              issuer: 'Fixture',
              accountName: 'Pending',
              secret: Uint8List.fromList(List.filled(20, 5)),
            ),
            localId: 'local-fixturefixturefixture',
            batchNonce: 'v2:BBBBBBBBBBBBBBBBBBBBBB',
            admissionId: 'AAAAAAAAAAAAAAAAAAAAAA',
            createdAtMs: 10,
          ),
        ]);
      }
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
      var otherWorkspace = false, cleared = false, stale = false;
      final bound =
          action == 'off' ||
          hasPending ||
          action == 'stale' ||
          action == 'report';
      var online = false, queuedReport = false;
      final restart = action == 'keep-restart' || action == 'discard-restart';
      final acknowledged = <Object?>[],
          sent = <Object?>[],
          uploaded = <Object?>[];
      final notice = {
        'keyId': 'a' * 32,
        'installId': install,
        'generation': 1,
        'signature': 'A' * 86,
      };
      final erases = <Object?>[];
      Map<String, Object?> scope() => {
        'owner': owner,
        'install': install,
        'epoch': 0,
        'namespace': 'fixture',
        'path': otherWorkspace ? '$path.other' : path,
      };
      native(
        'workspace-admission',
        (call) async => switch (call.method) {
          'discover' when cleared => {
            'status': 'unavailable',
            'createAllowed': false,
            'reason': 'DISABLED',
            'scope': null,
          },
          'retiredForUpload' when restart && online && cleared => {
            'scope': scope(),
            'queue': action == 'keep-restart' ? 'keep' : 'discard',
          },
          'discover' => {
            'status': 'ready',
            'createAllowed': false,
            'reason': null,
            'scope': scope(),
          },
          'requireBoundSession' when bound && !cleared => {'scope': scope()},
          'requireBoundSession' when action == 'mismatch' => {
            'scope': {...scope(), 'owner': 'different-owner'},
          },
          _ => throw PlatformException(code: 'SESSION_MISMATCH'),
        },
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
          case 'syncInstallIdGet':
            return {'installId': install};
          case 'readOwnerState':
            return {'enabled': !cleared, 'epoch': cleared ? 1 : 0};
          case 'syncEnrollmentJournal':
            return cleared
                ? null
                : {
                    'keyId': (stale ? 'b' : 'a') * 32,
                    'publicKey': Uint8List.fromList([4, ...List.filled(64, 1)]),
                    'generation': 1,
                    'installId': install,
                    'phase': 'confirmed',
                    'actionDigest': 'b' * 64,
                  };
          case 'syncDisableNotices':
            expectSync(call.arguments, {'owner': owner});
            return {
              'notices': [if (queuedReport) notice],
            };
          case 'syncAcknowledgeDisabled':
            acknowledged.add(call.arguments);
            queuedReport = false;
            return true;
          case 'syncDisableBound':
            erases.add(call.arguments);
            queuedReport = action == 'report';
            cleared = true;
            if (action == 'discard-restart') {
              throw PlatformException(code: 'INTERRUPTED_FIXTURE');
            }
            return {
              'seedsPurged': true,
              'keyDeleted': true,
              'epoch': 1,
              'retiredThrough': 0,
            };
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
          case 'generate':
            nativeGenerations++;
            return '123456';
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
            '/auth/native/renew' when online => (
              status: 200,
              body: {
                'access': 'synthetic-bearer',
                'access_expires_at':
                    DateTime.now().millisecondsSinceEpoch + 3600000,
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
      Widget root() => buildAndroidNativeRootForTest(
        session: session,
        request: (method, path, {body, query, required bearer}) async {
          bearerCalls++;
          if (online && path == '/v1/manage/session') {
            return SessionResponse(200, jsonEncode({'ownerId': owner}));
          }
          if (online && path == '/v1/manage/session?view=cache-v1') {
            return SessionResponse(
              200,
              jsonEncode({'ownerId': owner, 'sessionId': 'b' * 64}),
            );
          }
          if (online && path == '/v1/manage/totp/batch-begin' && restart) {
            final batch = jsonDecode(body!) as Map;
            uploaded.add(batch['admissionId']);
            return SessionResponse(
              201,
              jsonEncode({
                'status': 'saved',
                'protocol': 3,
                'admissionId': batch['admissionId'],
                'entryIds': ['confirmed-synthetic-id'],
              }),
            );
          }
          if (online && path == '/v1/manage/seed-sync/report-disabled') {
            expectSync(method, 'POST');
            expectSync(bearer, 'synthetic-bearer');
            sent.add(jsonDecode(body!));
            return SessionResponse(
              200,
              jsonEncode({
                'state': 'retired',
                'keyId': notice['keyId'],
                'installId': install,
                'generation': 1,
              }),
            );
          }
          return const SessionResponse(503, '{}');
        },
      );
      await t.pumpWidget(root());
      for (var i = 0; i < 15; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(session.phase, NativeSessionPhase.offline);
      expect(session.session, isNull);
      expect(find.text('Synthetic service'), findsOneWidget);
      if (action != 'codes') {
        t.view.physicalSize = const Size(390, 1240);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        Future<void> settleUI() async {
          for (var i = 0; i < 12; i++) {
            await t.pump(const Duration(milliseconds: 100));
          }
        }

        await t.tap(find.byTooltip('Account & security'));
        await settleUI();
        await t.tap(find.text('Account & security'));
        await settleUI();
        final tile = find.byKey(const Key('offline-setting-toggle'));
        final setting = t.widget<SwitchListTile>(tile);
        if (bound) {
          expect(setting.value, isTrue);
          expect(setting.onChanged, isNotNull);
          await t.ensureVisible(tile);
          await t.tap(find.text('Offline authenticator codes'));
          await settleUI();
          expect(find.text('Turn off offline codes?'), findsOneWidget);
          expect(
            find.text('Sync when online'),
            hasPending ? findsOneWidget : findsNothing,
          );
          if (hasPending) {
            expect(
              find.textContaining('encrypted for upload only'),
              findsOneWidget,
            );
          }
          if (action == 'stale') stale = true;
          await t.tap(
            find.text(switch (action) {
              'keep' || 'keep-restart' => 'Sync when online',
              'discard' || 'discard-restart' => 'Discard',
              _ => 'Delete and turn off',
            }),
          );
          await settleUI();
          expect(
            erases,
            action == 'stale'
                ? isEmpty
                : [
                    {
                      'owner': owner,
                      'install': install,
                      'epoch': 0,
                      'keyId': 'a' * 32,
                      'queue': action.startsWith('discard')
                          ? 'discard'
                          : 'keep',
                    },
                  ],
          );
          final after = t.widget<SwitchListTile>(tile);
          expect(after.value, action == 'stale');
          expect(
            t.widget<SwitchListTile>(tile).onChanged == null,
            action != 'stale',
          );
        } else {
          expect(setting.onChanged, isNull);
          expect(erases, isEmpty);
        }
        expect(bearerCalls, 0);
        if (action == 'report') {
          expect(queuedReport, isTrue);
          expect(sent, isEmpty);
          expect(acknowledged, isEmpty);
          online = true;
          await session.forceRenew();
          await settleUI();
          expect(session.phase, NativeSessionPhase.signedIn);
          expect(sent, [notice]);
          expect(acknowledged, [
            {
              'owner': owner,
              'keyId': notice['keyId'],
              'installId': install,
              'generation': 1,
            },
          ]);
          expect(queuedReport, isFalse);
        }
        if (restart) {
          expect(uploaded, isEmpty);
          final generationsAtOff = nativeGenerations;
          await t.pumpWidget(const SizedBox.shrink());
          final beforeRestart = EncryptedWorkspaceDatabase.open(
            path: path,
            key: key(),
            owner: owner,
            install: install,
            epoch: 0,
            allowCreate: false,
          );
          expect(PendingAddStore(beforeRestart).list(), hasLength(1));
          beforeRestart.close();
          online = true;
          await t.pumpWidget(root());
          await settleUI();
          expect(
            uploaded,
            action == 'keep-restart' ? ['AAAAAAAAAAAAAAAAAAAAAA'] : isEmpty,
          );
          expect(nativeGenerations, generationsAtOff);
        }
        await t.pumpWidget(const SizedBox.shrink());
        if (hasPending) {
          final reopened = EncryptedWorkspaceDatabase.open(
            path: path,
            key: key(),
            owner: owner,
            install: install,
            epoch: 0,
            allowCreate: false,
          );
          expect(
            PendingAddStore(reopened).list(),
            action == 'keep' ? hasLength(1) : isEmpty,
          );
          reopened.close();
        }
        return;
      }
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
    });
  }
}
