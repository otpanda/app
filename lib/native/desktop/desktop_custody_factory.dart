import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../desktop_platform.dart' show DesktopOs;
import '../native_auth.dart';
import 'desktop_custody.dart';
import 'desktop_files.dart';
import 'linux_secret_service.dart';
import 'macos_keychain.dart';
import 'software_key_backend.dart';
import 'windows_cng.dart';

/// Result of trying to open desktop custody. Either [custody] works (a startup
/// self-test passed on this machine) or [reason] says why not. There is no
/// degraded mode: a failed self-test leaves custody unavailable.
class DesktopCustodyAvailability {
  const DesktopCustodyAvailability.ready(
    DesktopCustody this.custody,
    this.tested,
  ) : reason = null;
  const DesktopCustodyAvailability.unavailable(String this.reason)
    : custody = null,
      tested = const [];
  final DesktopCustody? custody;

  /// Backends whose self-test ran, in order, with their outcome.
  final List<String> tested;
  final String? reason;
}

class _Candidate {
  const _Candidate(this.backend, this.vault);
  final DesktopKeyBackend backend;
  final DesktopSecretVault vault;
}

/// Create, sign, verify, delete one throwaway key and round-trip one vault
/// item. A pass proves the facility works for this user now; it does not prove
/// hardware. Tier comes only from the created key's own attributes.
Future<DesktopKeyProtection> desktopSelfTest(
  DesktopKeyBackend backend,
  DesktopSecretVault vault,
) async {
  final r = Random.secure();
  final id = List.generate(
    16,
    (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  final made = await backend.create(id);
  try {
    final msg = Uint8List.fromList(List.generate(24, (_) => r.nextInt(256)));
    final der = await backend.signDer(id, msg);
    if (!verifyDer(made.publicKey, msg, der)) {
      throw const NativeAuthException('selftest_signature');
    }
    final again = await backend.publicKey(id);
    if (again == null || again.length != 65) {
      throw const NativeAuthException('selftest_public');
    }
  } finally {
    await backend.delete(id);
  }
  if (await backend.publicKey(id) != null) {
    throw const NativeAuthException('selftest_delete');
  }
  final name = 'selftest/$id';
  final v = Uint8List.fromList([1, 2, 3, 4]);
  await vault.write(name, v);
  try {
    final back = await vault.read(name);
    if (back == null || back.length != 4 || back[3] != 4) {
      throw const NativeAuthException('selftest_vault');
    }
  } finally {
    await vault.delete(name);
  }
  return made.protection;
}

/// Opens custody for [os] in a dedicated `otpanda-desktop-custody` child of
/// [parentDir] (the per-user app support directory from path_provider). Does not enable sign-in:
/// `DesktopPlatform.authReady` stays the root's decision.
Future<DesktopCustodyAvailability> openDesktopCustody(
  DesktopOs os,
  Directory parentDir,
) async {
  // A dedicated child directory: it is chmod 0700 and swept for temp files, so
  // it must never be a directory shared with anything else.
  final stateDir = Directory(
    '${parentDir.path}${Platform.pathSeparator}otpanda-desktop-custody',
  );
  final cell = FileStateCell(stateDir, 'custody-v1.json');
  final List<_Candidate> candidates;
  switch (os) {
    case DesktopOs.linux:
      final v = SecretServiceVault();
      candidates = [
        _Candidate(
          SecretVaultKeyBackend(
            v,
            'Secret Service (key scalar)',
            backendId: 'secret-service-p256',
          ),
          v,
        ),
      ];
    case DesktopOs.windows:
      final v = DpapiVault(Directory('${stateDir.path}\\vault'));
      candidates = [_Candidate(CngKeyBackend(), v)];
    case DesktopOs.macos:
      final v = MacKeychainVault();
      candidates = [
        _Candidate(MacSecKeyBackend(), v),
        _Candidate(
          SecretVaultKeyBackend(
            v,
            'macOS Keychain (key scalar)',
            backendId: 'keychain-scalar-p256',
          ),
          v,
        ),
      ];
  }
  // A manifest that already names a backend keeps it: keys are never opened
  // through another facility, so a failure there is reported, not bypassed.
  String? pinned;
  try {
    pinned = await _pinnedBackend(cell);
  } on NativeAuthException catch (e) {
    return DesktopCustodyAvailability.unavailable(e.kind);
  }
  final tested = <String>[];
  for (final c in candidates) {
    if (pinned != null && c.backend.id != pinned) continue;
    try {
      final p = await desktopSelfTest(c.backend, c.vault);
      tested.add('${c.backend.id}: ok (${p.tier.name}, ${p.facility})');
      return DesktopCustodyAvailability.ready(
        DesktopCustody(backend: c.backend, vault: c.vault, state: cell),
        tested,
      );
    } on NativeAuthException catch (e) {
      tested.add('${c.backend.id}: ${e.kind}');
    } catch (e) {
      tested.add('${c.backend.id}: ${e.runtimeType}');
    }
  }
  return DesktopCustodyAvailability.unavailable(
    pinned != null && tested.isEmpty
        ? 'custody_backend_mismatch'
        : 'self_test_failed: ${tested.join('; ')}',
  );
}

Future<String?> _pinnedBackend(DesktopStateCell cell) => cell.transact<String?>(
  (raw) {
    if (raw == null) return (next: null, result: null);
    try {
      final v = jsonDecode(raw);
      final b = v is Map ? v['backend'] : throw const FormatException('shape');
      if (b != null && b is! String) throw const FormatException('backend');
      return (next: null, result: b as String?);
    } on FormatException {
      throw const NativeAuthException('custody_unreadable');
    }
  },
);
