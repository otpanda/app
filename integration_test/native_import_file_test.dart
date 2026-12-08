// Needs an Android emulator/device and the API repo harness
// (tool/native-roundtrip-harness.mjs) via `adb reverse`, plus the fixture file
// pushed to /sdcard/Download and a host-side driver that picks it in the real
// system document picker. Run with tool/android-import-file-qualification.sh.
//
// Import-from-file acceptance for the #362 bug class: the REAL _Boot
// composition (buildAndroidNativeRootForTest: the production guardedImportFile
// + ForegroundSettle wiring), the REAL AndroidImportPicker channel, the REAL
// ImportPickerHost and the REAL ACTION_OPEN_DOCUMENT DocumentsUI. On a0.16 the
// picked file was silently dropped before the review page (foreground race);
// this test fails unless the review page appears with the fixture accounts.
// The confirm IS exercised against the REAL Android import journal: the pinned
// harness predates the protocol-3 import endpoints and answers batch-begin
// without saving (the review page reports 'Nothing was saved'); the current
// API saves and the page returns to the transfer page. Either way that
// proves claim/clear round-trip protocol-3 records on the real Kotlin store -
// a0.16/a0.17 rejected v3 records there and blocked every import as 'a
// previous import needs recovery'. Doubles: the Custom Tab (harness mints the
// code) and the in-memory device-id store, as in native_roundtrip_test.dart.
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:otpanda_client/native/android_adapters.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_root_io.dart';
import 'package:otpanda_client/native/native_session.dart';

const _harness = String.fromEnvironment(
  'HARNESS',
  defaultValue: 'http://127.0.0.1:8787',
);
const _prodApi = 'https://otpanda-api.abrahammurciano.workers.dev';

class _MemStore implements NativeSecureStore {
  String? id;
  @override
  Future<String?> readDeviceId() async => id;
  @override
  Future<void> writeDeviceId(String v) async => id = v;
  @override
  Future<void> clear() async => id = null;
}

class _NoGoogle implements GoogleIdTokenSource {
  @override
  bool get available => false;
  @override
  Future<String?> idToken({required String nonce}) async => null;
}

Future<Map<String, dynamic>> _h(
  String method,
  String path, [
  Object? body,
]) async {
  final c = HttpClient();
  try {
    final r = await c.openUrl(method, Uri.parse('$_harness$path'));
    if (body != null) {
      r.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
      r.add(utf8.encode(jsonEncode(body)));
    }
    final res = await r.close();
    final t = await res.transform(utf8.decoder).join();
    return {
      'status': res.statusCode,
      ...(jsonDecode(t) as Map<String, dynamic>),
    };
  } finally {
    c.close(force: true);
  }
}

class _HarnessBrowser implements BrowserHandoff {
  @override
  Future<Uri?> run(Uri url) async {
    final p = Uri.splitQueryString(url.fragment);
    final m = await _h('POST', '/__harness/mint', {'challenge': p['c']});
    expect(m['status'], 200, reason: 'harness refused to mint');
    return Uri.parse(
      '$_prodApi/app-return#code=${Uri.encodeQueryComponent(m['code'] as String)}&state=${Uri.encodeQueryComponent(p['s']!)}',
    );
  }
}

Future<void> _until(WidgetTester t, Finder f, {int secs = 20}) async {
  final end = DateTime.now().add(Duration(seconds: secs));
  while (DateTime.now().isBefore(end)) {
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 250)),
    );
    await t.pump(const Duration(milliseconds: 100));
    if (f.evaluate().isNotEmpty) return;
  }
  // Synthetic fixture only: include visible text to diagnose the failed stage.
  // ignore: avoid_print
  print(
    'VISIBLE: ${t.widgetList<Text>(find.byType(Text)).map((v) => v.data ?? '').join(' | ')}',
  );
  fail('never showed: $f');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'import from file: real system picker selection reaches the review page',
    (t) async {
      expect((await _h('GET', '/__harness/health'))['ok'], isTrue);
      final seed = await _h('POST', '/__harness/seed');
      expect(seed['status'], 200);

      final ks = AndroidKeystoreAdapter();
      await ks.deleteKey();
      final controller = NativeSessionController(
        NativeAuth(
          post: androidJsonPost(_harness),
          keystore: ks,
          browser: _HarnessBrowser(),
          google: _NoGoogle(),
          store: _MemStore(),
          apiOrigin: _prodApi,
          launchUrl: (c, s) => Uri.parse(
            'https://harness.invalid/#c=${Uri.encodeQueryComponent(c)}&s=${Uri.encodeQueryComponent(s)}',
          ),
        ),
      );
      await t.runAsync(() => controller.auth.signInWithBrowser());
      await t.runAsync(() => controller.start());
      expect(controller.phase, NativeSessionPhase.signedIn);

      await t.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
        buildAndroidNativeRootForTest(
          session: controller,
          request: androidBearerRequest(_harness),
        ),
      );

      // Codes page with the seeded entry.
      await _until(t, find.text('Fictional service'), secs: 40);

      // Profile -> Settings -> Transfer codes -> Import file.
      await _until(t, find.byTooltip('Account & security'));
      await t.tap(find.byTooltip('Account & security'));
      await _until(t, find.text('Transfer codes'));
      await t.tap(find.text('Transfer codes'));
      await _until(t, find.text('Import file'));
      await t.tap(find.text('Import file'));

      // The real DocumentsUI is up now; the host script picks the fixture
      // file. On the buggy a0.16 wiring the selection was dropped silently
      // and the review page never came; give the host ample time.
      await _until(t, find.text('Smoke Red'), secs: 120);
      await _until(t, find.text('Smoke Green'));
      await _until(t, find.text('Smoke Blue'));

      // Confirm. The begin request must reach the server (the pinned harness
      // answers it without saving), so the page reports notSaved. On the
      // a0.16/a0.17 bug the v3 claim throws in the Kotlin store and the page
      // shows the import-check block instead.
      await t.ensureVisible(find.text('Import 3 accounts'));
      await t.pumpAndSettle();
      await t.tap(find.text('Import 3 accounts'));
      // Either way the begin request reached the server and the Kotlin store
      // took the v3 record: an API without the protocol-3 import endpoints
      // answers without saving (notSaved); the current API saves, and the
      // review page returns to the transfer page it came from.
      await _until(
        t,
        find.byWidgetPredicate((w) {
          if (w is! Text) return false;
          final d = w.data ?? '';
          return d == 'Nothing was saved. You can try again.' ||
              d == 'Import saved.' ||
              d == 'Import codes';
        }),
        secs: 60,
      );
      expect(
        find.textContaining('check your earlier import first'),
        findsNothing,
      );
    },
  );
}
