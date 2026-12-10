import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/avatar_cache_io.dart' as io;

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('avatar-cache-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('round-trips bytes under a key', () async {
    final store = io.createAvatarStore(directory: () async => dir)!;
    await store.write('k1', Uint8List.fromList([1, 2, 3]));
    final got = await store.read('k1');
    expect(got!.bytes, [1, 2, 3]);
    expect(got.savedAtMs, greaterThan(0));
  });

  test('writing a second photo removes files of older photos', () async {
    final store = io.createAvatarStore(directory: () async => dir)!;
    await store.write('k1', Uint8List.fromList([1]));
    await store.write('k2', Uint8List.fromList([2]));
    expect(dir.listSync().length, 1);
    expect(await store.read('k1'), isNull);
    expect((await store.read('k2'))!.bytes, [2]);
  });

  test('a corrupt entry reads as a miss', () async {
    final store = io.createAvatarStore(directory: () async => dir)!;
    File('${dir.path}/avatar-broken.json').writeAsStringSync('not json');
    expect(await store.read('broken'), isNull);
  });

  test('encoded payload survives base64 padding', () async {
    final store = io.createAvatarStore(directory: () async => dir)!;
    final bytes = Uint8List.fromList(List.generate(31, (i) => i));
    await store.write('k1', bytes);
    final raw = jsonDecode(
      File('${dir.path}/avatar-k1.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    expect(base64Decode(raw['bytes'] as String), bytes);
  });
}
