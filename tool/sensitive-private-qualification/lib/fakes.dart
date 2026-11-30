import 'dart:typed_data';
import 'dart:async';

import 'package:sensitive_private_engine/native/native_auth.dart';

int mutationAttempts = 0;
Never mutation(String reason) {
  mutationAttempts++;
  throw StateError(reason);
}

class Ks implements NativeKeystore {
  Future<Uint8List> ensureKey() async =>
      Uint8List.fromList([4, ...List.filled(64, 1)]);
  Future<Uint8List> beginNewKey() => ensureKey();
  Future<void> commitNewKey() async => mutation('commit');
  Future<void> discardNewKey() async => mutation('discard');
  Future<bool> hasPendingKey() async => false;
  Future<Uint8List> signDer(Uint8List m, {bool pending = false}) async =>
      Uint8List.fromList([48, 6, 2, 1, 1, 2, 1, 1]);
  Future<void> deleteKey() async => mutation('no custody deletion');
}

class Store implements NativeSecureStore {
  Future<String?> readDeviceId() async => 'device';
  Future<void> writeDeviceId(String id) async => mutation('no custody write');
  Future<void> clear() async => mutation('no custody clear');
}

class Browser implements BrowserHandoff {
  Future<Uri?> run(Uri url) async => null;
}

class Google implements GoogleIdTokenSource {
  bool get available => false;
  Future<String?> idToken({required String nonce}) async => null;
}
