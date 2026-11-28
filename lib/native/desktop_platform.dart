import 'dart:typed_data';

import 'native_auth.dart';

/// Desktop targets of the shared account shell.
enum DesktopOs {
  linux('linux'),
  macos('mac'),
  windows('windows');

  const DesktopOs(this.describeName);

  /// The closed OS family the server accepts in /v1/manage/session/describe.
  final String describeName;
}

/// Everything the shared native root needs from a desktop OS. Pure Dart: no
/// dart:io, no plugin. A real implementation (per OS) must honour these rules.
///
/// - [keystore]: the renewal key is EC P-256 and signs with ECDSA-SHA256 (DER).
///   The private key must be created and held by an OS facility that does not
///   export it (macOS Keychain or Secure Enclave, Windows CNG with TPM or
///   Platform Crypto Provider where present, Linux: no non-exportable software
///   key store exists, so a Linux adapter must say what protection it really
///   gives). A key file or a plaintext bearer or renewal secret on disk is not
///   allowed.
/// - [browser]: runs the sign-in URL in the system browser and returns the
///   URI the server redirects to, or null if cancelled. The URI must pass
///   `parseAppReturn` (https, the API origin, path /app-return, fragment only).
///   Desktop cannot be an Android App Link, so the server must define and
///   verify a desktop redirect before an adapter can return one.
/// - [store]: the (non-secret) device id, bound to the key above.
abstract interface class DesktopPlatform {
  DesktopOs get os;

  /// True only when every adapter below is a real, server-supported
  /// implementation. While false the root shows the shared shell with an honest
  /// "sign-in not available on this desktop yet" message and never touches the
  /// auth routes.
  bool get authReady;

  NativeKeystore get keystore;
  BrowserHandoff get browser;
  NativeSecureStore get store;
  RecognitionStore? get recognition;

  /// Display-only device name for the device list. Null sends none.
  Future<String?> deviceLabel();
}

/// Production default until a real adapter and the server's desktop client kind
/// exist. It cannot sign in and holds nothing. It never reuses the Android
/// client kind.
final class UnsupportedDesktopPlatform implements DesktopPlatform {
  UnsupportedDesktopPlatform(this.os);
  @override
  final DesktopOs os;
  @override
  bool get authReady => false;
  @override
  NativeKeystore get keystore => const _UnsupportedKeystore();
  @override
  BrowserHandoff get browser => const _UnsupportedBrowser();
  @override
  NativeSecureStore get store => const _NoStore();
  @override
  RecognitionStore? get recognition => null;
  @override
  Future<String?> deviceLabel() async => null;
}

const _unsupported = NativeAuthException('platform_unsupported');

final class _UnsupportedKeystore implements NativeKeystore {
  const _UnsupportedKeystore();
  @override
  Future<Uint8List> ensureKey() => Future.error(_unsupported);
  @override
  Future<Uint8List> beginNewKey() => Future.error(_unsupported);
  @override
  Future<void> commitNewKey() => Future.error(_unsupported);
  @override
  Future<void> discardNewKey() async {}
  @override
  Future<bool> hasPendingKey() async => false;
  @override
  Future<Uint8List> signDer(Uint8List message, {bool pending = false}) =>
      Future.error(_unsupported);
  @override
  Future<void> deleteKey() async {}
}

final class _UnsupportedBrowser implements BrowserHandoff {
  const _UnsupportedBrowser();
  @override
  Future<Uri?> run(Uri url) => Future.error(_unsupported);
}

/// No device id is ever stored, so renewal at start is "signed out" with no
/// network call.
final class _NoStore implements NativeSecureStore {
  const _NoStore();
  @override
  Future<String?> readDeviceId() async => null;
  @override
  Future<void> writeDeviceId(String id) => Future.error(_unsupported);
  @override
  Future<void> clear() async {}
}
