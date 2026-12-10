import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/native_profile_cache.dart';
import 'package:otpanda_client/profile_cache.dart';

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('profile-cache-'));
  tearDown(() => dir.deleteSync(recursive: true));

  NativeProfileCache open() => NativeProfileCache(directory: () async => dir);

  test('round-trips email, photo and name through the disk file', () {
    final cache = open();
    const pic = 'https://lh3.googleusercontent.com/a/p.jpg';
    cache.profileWrite('o-1', 's-1', 'a@b.com', pic, name: 'A B');
    final got = parseCachedProfile(cache.profileRead('o-1', 's-1'));
    expect(got!.email, 'a@b.com');
    expect(got.picture, pic);
    expect(got.name, 'A B');
  });

  test('sync read waits for a fresh file load before writing', () async {
    File('${dir.path}/profile-identity-v1.json').writeAsStringSync(
      jsonEncode({
        'ownerId': 'o-1',
        'email': 'old@b.com',
        'picture': 'https://lh3.googleusercontent.com/a/old.jpg',
        'savedAt': 1,
      }),
    );
    final cache = open();
    cache.profileWrite('o-1', 's-1', 'new@b.com', null);
    expect(
      parseCachedProfile(cache.profileRead('o-1', 's-1'))!.email,
      'new@b.com',
    );
    // The eventual write merges over what was on disk, not over an empty
    // preloaded state.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final onDisk = jsonDecode(
      File('${dir.path}/profile-identity-v1.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    expect(onDisk['email'], 'new@b.com');
    expect(onDisk['ownerId'], 'o-1');
  });

  test('fresh store answers a wildcard read; scoped reads miss', () async {
    final cache = open();
    cache.profileWrite('o-1', 's-1', 'a@b.com', null);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final afterLoad = open();
    expect(
      parseCachedProfile(await afterLoad.profileReadDeferred('', ''))?.email,
      'a@b.com',
    );
    expect(afterLoad.profileRead('o-2', 's-9'), '');
  });

  test('clear removes the identity and the file', () async {
    final cache = open();
    cache.profileWrite('o-1', 's-1', 'a@b.com', null);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(File('${dir.path}/profile-identity-v1.json').existsSync(), isTrue);
    cache.profileClear();
    expect(cache.profileRead('o-1', 's-1'), '');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(File('${dir.path}/profile-identity-v1.json').existsSync(), isFalse);
  });

  test('a corrupt file reads empty and does not throw', () async {
    File('${dir.path}/profile-identity-v1.json').writeAsStringSync('not json');
    final cache = open();
    expect(await cache.profileReadDeferred('', ''), '');
  });
}
