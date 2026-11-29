// DEBUG fixture entrypoint only: build with
//   flutter build apk --debug --flavor google -t tool/android-export-lifecycle/export_fixture_main.dart
// Never part of a release build. It needs the debug-only channel "lockfx/driver" that only the debug fixture Activity registers (mode=export).
//
// What is REAL: the Flutter engine, the real MainActivity lifecycle, the real PasskeyHost (Credential Manager) over the real "app.otpanda/passkey" channel, and the real
// ExportCodesPage with its real lifecycle guard. What is FAKE: the entry source (synthetic entries, no server, no seal), the file saver (logs only, no SAF chooser) and
// the credential provider (the debug-only SyntheticProviderService). No account, key or secret of the user is involved.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/native/native_passkey.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/transfer/export_entry.dart';
import 'package:otpanda_client/transfer/export_pages.dart';
import 'package:otpanda_client/transfer/export_plan.dart';
import 'package:otpanda_client/transfer/qr_view.dart';
import 'package:otpanda_client/transfer/sealed_export_source.dart';

const _driver = MethodChannel('lockfx/driver');
AppLifecycleState _life = AppLifecycleState.resumed;

/// The QR watcher. The host-VM test cancels it; on a device it runs for the process.
Timer? qrWatcher;

Future<void> _log(String name, [Map<String, Object?> kv = const {}]) async {
  try {
    await _driver.invokeMethod('log', {
      'name': name,
      'kv': {'life': _life.name, ...kv.map((k, v) => MapEntry(k, '$v'))},
    });
  } catch (_) {}
}

class _Life with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _life = state;
    _log('lifecycle', {'state': state.name});
  }
}

String _b64u(List<int> b) => base64Url.encode(b).replaceAll('=', '');

/// Synthetic entries and a REAL Credential Manager passkey step. The assertion
/// is only awaited and logged, never verified (there is no server here).
final class _FixtureSource implements ExportEntrySource, ExportCancelable {
  int attempts = 0;
  int cancels = 0;

  @override
  ({bool available, String? reason}) get availability =>
      (available: true, reason: null);

  @override
  void cancel() {
    cancels++;
    _log('source_cancel', {'n': cancels});
  }

  @override
  Future<List<ExportedEntry>> exportEntries() async {
    final n = ++attempts;
    final challenge = _b64u(List<int>.generate(32, (i) => (i * 7 + n) & 0xff));
    final request = jsonEncode({
      'rpId': 'otpanda.github.io',
      'challenge': challenge,
      'userVerification': 'required',
      'timeout': 120000,
      'allowCredentials': [
        {
          'type': 'public-key',
          'id': _b64u(utf8.encode('synthetic-fixture-credential')),
        },
      ],
    });
    await _log('passkey_start', {'n': n});
    String? r;
    try {
      r = await AndroidPasskeySource().get(request);
    } on PasskeyException catch (e) {
      await _log('passkey_return', {'n': n, 'value': 'error_${e.code}'});
      throw const ExportAuthException(ExportAuthOutcome.failed);
    }
    if (r == null) {
      await _log('passkey_return', {'n': n, 'value': 'cancelled'});
      throw const ExportAuthException(ExportAuthOutcome.cancelled);
    }
    await _log('passkey_return', {'n': n, 'value': 'ok'});
    return [
      for (var i = 0; i < 2; i++)
        ExportedEntry(
          entryId: 'fx$i',
          label: 'Synthetic $i',
          account: 'synthetic$i@example.invalid',
          issuer: 'Fixture',
          catalogId: null,
          algorithm: OtpAlgorithm.sha1,
          digits: 6,
          period: 30,
          secret: Uint8List.fromList(
            List<int>.generate(20, (j) => (j + i * 3 + 1) & 0xff),
          ),
        ),
    ];
  }
}

Element? _findText(String t) {
  Element? hit;
  void visit(Element e) {
    if (hit != null) return;
    final w = e.widget;
    if (w is Text && w.data == t) {
      hit = e;
      return;
    }
    e.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  return hit;
}

bool _hasQr() {
  var found = false;
  void visit(Element e) {
    if (found) return;
    if (e.widget is QrView) {
      found = true;
      return;
    }
    e.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  return found;
}

/// A real pointer down and up at the centre of the tile text, through the real
/// gesture pipeline (no semantics or uiautomator needed).
bool _tap(String text) {
  final e = _findText(text);
  final box = e?.renderObject;
  if (e == null || box is! RenderBox || !box.attached) return false;
  final p = box.localToGlobal(box.size.center(Offset.zero));
  final b = GestureBinding.instance;
  b.handlePointerEvent(PointerDownEvent(pointer: 4242, position: p));
  b.handlePointerEvent(PointerUpEvent(pointer: 4242, position: p));
  return true;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  Map<dynamic, dynamic>? cfg;
  try {
    cfg = await _driver.invokeMethod<Map<dynamic, dynamic>>('config');
  } catch (_) {
    cfg = null;
  }
  if (cfg == null || cfg['mode'] != 'export') {
    runApp(const SizedBox.shrink());
    return;
  }
  WidgetsBinding.instance.addObserver(_Life());
  final tile = cfg['action'] == 'qr' ? 'Google Authenticator' : 'Aegis';
  final src = _FixtureSource();
  var saves = 0;
  runApp(
    MaterialApp(
      theme: buildOtpandaTheme(Brightness.light),
      home: ExportCodesPage(
        entries: src,
        saveFile: (name, text) async {
          saves++;
          // Only the file name and length are logged, never the content.
          await _log('save_called', {
            'n': saves,
            'file': name,
            'bytes': text.length,
          });
          return true;
        },
        newUuid: () => '00000000-0000-4000-8000-000000000000',
      ),
    ),
  );
  // Report when the real QR view enters or leaves the tree and its lifecycle.
  var qr = false;
  qrWatcher = Timer.periodic(const Duration(milliseconds: 50), (_) {
    final now = _hasQr();
    if (now != qr) {
      qr = now;
      _log('qr_visible', {'value': now ? 1 : 0});
    }
  });
  for (var i = 0; i < 100 && _findText(tile) == null; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  await _log('tiles_ready', {'tile': tile, 'found': _findText(tile) != null});
  await Future<void>.delayed(const Duration(milliseconds: 1500));
  await _log('tap_tile', {'tile': tile, 'hit': _tap(tile)});
}
