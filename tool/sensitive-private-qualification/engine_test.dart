import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sensitive_private_engine/native/native_auth.dart';
import 'package:sensitive_private_engine/native/native_session.dart';
import 'package:sensitive_private_engine/native/private_channel.dart';
import 'package:sensitive_private_engine/native/private_executor.dart';
import 'package:sensitive_private_engine/fakes.dart';

// Fixture-only received-frame corruption. The real messenger still carries bytes.
class RaceChannel extends MethodChannel {
  RaceChannel(this.race) : super('app.otpanda/sensitive-private-v1');
  final bool Function() race;
  @override
  void setMethodCallHandler(Future<dynamic> Function(MethodCall)? handler) {
    super.setMethodCallHandler(handler == null ? null : (call) async {
      final value = await handler(call);
      if (race() && call.method == 'post' && (call.arguments as Map)['step'] == 'enroll-final-state' && value is Map && value['kind'] == 'response') {
        return {...value, 'received': {...value['received'] as Map, 'revision': 999}};
      }
      return value;
    });
  }
}
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('read-only Host wire channel executor join, no disk or keystore', (tester) async {
    const driver = MethodChannel('org.otpanda.qualify/driver');
    final disk=await driver.invokeMethod<Map<dynamic,dynamic>>('diskPrepare');
    expect(disk!['atomicMutated'],true);
    for(final result in disk['cases'] as List){expect(result['unchanged'],true);print('LEDGER_DISK_CASE=$result');}
    print('ATOMICFILE_MUTATING_BASELINE=$disk');
    for (final mode in ['closed','active','held']) {
      final auth = NativeAuth(
        post: (path, body) async => path.endsWith('challenge')
            ? (
                status: 200,
                body: <String, dynamic>{
                  'device_id': 'device',
                  'nonce': 'a' * 43,
                  'expires_at': 9000,
                },
              )
            : (
                status: 200,
                body: <String, dynamic>{
                  'device_id': 'device',
                  'access': 'fixture-only',
                  'access_expires_at': 9999999999999,
                },
              ),
        keystore: Ks(),
        browser: Browser(),
        google: Google(),
        store: Store(),
        apiOrigin: 'https://api.invalid',
        launchUrl: (a, b) => Uri.parse('https://app.invalid'),
      );
      final controller = NativeSessionController(auth);
      await controller.start();

      var calls=0, finals=0;
      final failures=<String>[];
      late PrivateRecoveryChannel channel;
      channel=PrivateRecoveryChannel(controller,(path,bearer,body) {
        calls++;
        if(bearer!='fixture-only')failures.add('bearer');
        final context=path.endsWith('session-context');
        if(!context){finals++;if(utf8.decode(body)!='{"id":"original"}')failures.add('scope');}
        final response=() async {
          if((!context && ['journal-change','overlap','close'].contains(mode)) || (context && mode=='bootstrap-overlap'))await driver.invokeMethod('hostSignal');
          if(!context && mode=='retire')channel.close();
          final now=DateTime.now().millisecondsSinceEpoch;
          final status=(context && mode=='bootstrap401') || (!context && mode=='401') ? 401 : !context && mode=='403' ? 403 : 200;
          return StreamReply(status,Stream.value(utf8.encode(jsonEncode({'ok':true,'result':context ? {
            'version':1,'ownerId':'owner','deviceId':'device','generation':0,'clientKind':'android','serverNow':now,'accessExpiresAt':now+120000,'accessExpiresInMs':120000,
          } : {
            'version':2,'ownerId':'owner','deviceId':'device','generation':0,'enrollmentId':'original','state':mode=='closed'?'closed':'committed',
            if(mode!='closed')...{'spkiSha256':mode=='hash'?'00'*32:'123d4c7ef2d1600a1b3a0f6addc60a10f05a3495c9409f2ecbf4cc095d000a6b','enrollmentState':mode=='held'?'held':'active'},
          }}))));
        }();
        return NetworkCall(response,(){});
      },channel:RaceChannel(()=>mode=='stamp-race'));
      final result=await driver.invokeMethod<Map<dynamic,dynamic>>('runDiskHost',mode);
      expect(result!['mutations'],0);expect(result['journalRestored'],true);
      expect(result['journalUnchanged'],mode!='journal-change');
      expect(mutationAttempts,0);expect(failures,isEmpty);
      expect(calls,mode=='bootstrap401'?1:2);expect(finals,mode=='bootstrap401'?0:1);
      if(['active','held','overlap','bootstrap-overlap'].contains(mode))expect(result['state'],'committed:${mode=='held'?'held':'active'}');
      if(mode=='closed'){expect(result['state'],'closed:none');expect(result['keyReads'],0);}
      if(['overlap','bootstrap-overlap'].contains(mode))expect(result['overlapRefused'],true);
      expect(result['diskUnchanged'],true);
      print('DISK_HOST_CASE=$result NETWORK_CALLS=$calls FINALS=$finals DART_MUTATIONS=$mutationAttempts');
      channel.close();controller.dispose();
    }
    // Must be last: permanent real process claim, fresh install only.
    {
      const mode='active';
      final auth = NativeAuth(
        post: (path, body) async => path.endsWith('challenge')
            ? (
                status: 200,
                body: <String, dynamic>{
                  'device_id': 'device',
                  'nonce': 'a' * 43,
                  'expires_at': 9000,
                },
              )
            : (
                status: 200,
                body: <String, dynamic>{
                  'device_id': 'device',
                  'access': 'fixture-only',
                  'access_expires_at': 9999999999999,
                },
              ),
        keystore: Ks(),
        browser: Browser(),
        google: Google(),
        store: Store(),
        apiOrigin: 'https://api.invalid',
        launchUrl: (a, b) => Uri.parse('https://app.invalid'),
      );
      final controller = NativeSessionController(auth);
      await controller.start();

      var calls=0, finals=0;
      final failures=<String>[];
      late PrivateRecoveryChannel channel;
      channel=PrivateRecoveryChannel(controller,(path,bearer,body) {
        calls++;
        if(bearer!='fixture-only')failures.add('bearer');
        final context=path.endsWith('session-context');
        if(!context){finals++;if(utf8.decode(body)!='{"id":"original"}')failures.add('scope');}
        final response=() async {
          if(!context && finals==2)await driver.invokeMethod('runtimeSignal');
          if(!context && mode=='retire')channel.close();
          final now=DateTime.now().millisecondsSinceEpoch;
          final status=(context && mode=='bootstrap401') || (!context && mode=='401') ? 401 : !context && mode=='403' ? 403 : 200;
          return StreamReply(status,Stream.value(utf8.encode(jsonEncode({'ok':true,'result':context ? {
            'version':1,'ownerId':'owner','deviceId':'device','generation':0,'clientKind':'android','serverNow':now,'accessExpiresAt':now+120000,'accessExpiresInMs':120000,
          } : {
            'version':2,'ownerId':'owner','deviceId':'device','generation':0,'enrollmentId':'original','state':mode=='closed'?'closed':'committed',
            if(mode!='closed')...{'spkiSha256':mode=='hash'?'00'*32:'123d4c7ef2d1600a1b3a0f6addc60a10f05a3495c9409f2ecbf4cc095d000a6b','enrollmentState':mode=='held'?'held':'active'},
          }}))));
        }();
        return NetworkCall(response,(){});
      },channel:RaceChannel(()=>mode=='stamp-race'));
      final result=await driver.invokeMethod<Map<dynamic,dynamic>>('runRuntime');
      expect(result!['retired'],true);expect(result['revision'],1);
      expect(result['pendingRefused'],true);expect(result['channelUnchangedAfterRefusals'],true);
      expect(mutationAttempts,0);expect(failures,isEmpty);expect(finals,2);
      print('RUNTIME_OWNER_CASE=$result NETWORK_CALLS=$calls FINALS=$finals DART_MUTATIONS=$mutationAttempts');
      channel.close();controller.dispose();
    }
    print('SENSITIVE_LEDGER_OBSERVER_PASS synthetic disk only, no keystore or actual custody');
  });
}
