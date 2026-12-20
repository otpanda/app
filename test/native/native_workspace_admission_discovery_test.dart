import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_workspace_admission.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/native-workspace-admission-discovery');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final admission = NativeWorkspaceAdmission(channel: channel);
  const scope = {
    'owner': 'disposable-owner',
    'install': 'AAAAAAAAAAAAAAAAAAAAAA',
    'epoch': 0,
    'namespace': 'fixture-only',
    'path': '/disposable/workspace.db',
  };
  Map<String, Object?> reply(String status, Object? reason, Object? value) => {
    'status': status,
    'reason': reason,
    'scope': value,
    'createAllowed': false,
  };
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'armed workspace is not absent, but a later ready read can succeed',
    () async {
      var calls = 0;
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => ++calls == 1
            ? reply('unavailable', 'NOT_ADMITTED', null)
            : reply('ready', null, scope),
      );
      await expectLater(
        admission.discover(),
        throwsA(isA<NativeWorkspaceBootstrapPending>()),
      );
      expect((await admission.discover())?.owner, 'disposable-owner');
    },
  );

  test('only exact native bootstrap signal is classified as pending', () async {
    for (final next in [
      reply('unavailable', 'AMBIGUOUS', null),
      reply('unavailable', 'DISABLED', null),
      reply('unavailable', 'NOT_ADMITTED', scope),
      reply('absent', 'NOT_ADMITTED', null),
    ]) {
      messenger.setMockMethodCallHandler(channel, (_) async => next);
      await expectLater(
        admission.discover(),
        throwsA(
          allOf(
            isA<StateError>(),
            isNot(isA<NativeWorkspaceBootstrapPending>()),
          ),
        ),
      );
    }
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => reply('absent', null, null),
    );
    expect(await admission.discover(), isNull);
  });
  test('pending requires all four exact fields even when null', () async {
    for (final key in ['status', 'scope', 'reason', 'createAllowed']) {
      final malformed = reply('unavailable', 'NOT_ADMITTED', null)
        ..remove(key)
        ..['unexpected'] = null;
      messenger.setMockMethodCallHandler(channel, (_) async => malformed);
      await expectLater(admission.discover(), throwsFormatException);
    }
  });
}
