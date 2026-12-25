// Runs only as a throwaway debug target. All workspace bytes and keys are synthetic.
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:otpanda_client/offline_totp/native_workspace_unlock.dart';
import 'package:otpanda_client/offline_totp/encrypted_workspace_database.dart';
import 'package:otpanda_client/offline_totp/secret_store.dart';
// ignore: implementation_imports
import 'package:sqlite3/src/ffi/libsqlite3.g.dart' as actual;

typedef NativeOpen = ffi.Int Function(ffi.Pointer<actual.sqlite3_char>, ffi.Pointer<ffi.Pointer<actual.sqlite3>>, ffi.Int, ffi.Pointer<actual.sqlite3_char>);
typedef NativeControl = ffi.Int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Int, ffi.Pointer<ffi.Void>);

@ffi.Native<NativeControl>(
  assetId: 'package:sqlite3/src/ffi/libsqlite3.g.dart',
  symbol: 'sqlite3_file_control',
)
external int appFileControl(ffi.Pointer<ffi.Void> db, ffi.Pointer<Utf8> name, int op, ffi.Pointer<ffi.Void> argument);

typedef NativeWitness = ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Uint64, ffi.Uint64);
typedef Witness = int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Void>, ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, ffi.Pointer<Utf8>, int, int);

const channel = MethodChannel('otpanda-test/623-witness');
const digest = String.fromEnvironment('OTP623_EXPECTED_ELF');
const candidate = bool.fromEnvironment('OTP623_WITNESS_CAPABLE');

void require(bool value, String error) {
  if (!value) throw StateError(error);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox.shrink());
  try {
    final dir = (await channel.invokeMethod<String>('files'))!;
    final path = '$dir/existing-workspace.db';
    final alternate = '$dir/different-inode.db';
    final before = File(path).readAsBytesSync();
    require(before.length > 4096, 'missing seeded fixture');
    final keys = FakeSecretStore();
    await keys.createIfAbsent('fixture', Uint8List.fromList(List.filled(32, 7)));
    Future<NativeWorkspaceUnlockSession> open(String owner) => NativeWorkspaceUnlockSession.open(
      keys: keys,
      namespace: 'fixture',
      path: path,
      owner: owner,
      install: 'fixture-install-623',
      epoch: 3,
      admittedFreshWorkspace: false,
      stillUnlocked: () => true,
    );
    try {
      final unexpected = await open('different-owner');
      unexpected.close();
      throw StateError('incorrect owner was admitted');
    } on WorkspaceDatabaseException catch (e) {
      require(e.error == WorkspaceDatabaseError.scopeMismatch, 'wrong owner reason');
    }
    final owner = await open('fixture-owner-623');
    try {
      final opener = ffi.Native.addressOf<ffi.NativeFunction<NativeOpen>>(actual.sqlite3_open_v2).cast<ffi.Void>();
      final control = ffi.Native.addressOf<ffi.NativeFunction<NativeControl>>(appFileControl).cast<ffi.Void>();
      final mapping = (await channel.invokeListMethod<Object>('loadAfterDart', {'expected': digest}))!;
      final witness = ffi.DynamicLibrary.open('libotp623_witness.so').lookupFunction<NativeWitness, Witness>('otp623_readonly_witness');
      final result = using((arena) => owner.database.with623ReadOnlyOwnerHandle((db) => witness(
        db, opener, control,
        path.toNativeUtf8(allocator: arena),
        alternate.toNativeUtf8(allocator: arena),
        (mapping[0] as String).toNativeUtf8(allocator: arena),
        mapping[1] as int,
        mapping[2] as int,
      )));
      require(result == (candidate ? 1 : 2), 'native witness result $result');
    } finally {
      owner.close();
    }
    final after = File(path).readAsBytesSync();
    require(after.length == before.length, 'fixture size changed');
    for (var i = 0; i < before.length; i++) {
      require(before[i] == after[i], 'fixture bytes changed');
    }
    require(['-journal', '-wal', '-shm'].every((suffix) => !File('$path$suffix').existsSync()), 'unexpected SQL sidecars');
    require(keys.creates == 1 && keys.deletes == 0, 'owner touched fixture key');
    await channel.invokeMethod<void>('verdict', candidate ? 'PASS:candidate exact, mismatch refusal, read-only' : 'PASS:stock unsupported, read-only');
  } catch (e) {
    await channel.invokeMethod<void>('verdict', 'FAIL:$e');
    rethrow;
  }
}
