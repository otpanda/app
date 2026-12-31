// ignore_for_file: avoid_print
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/auth_entry.dart';
import 'package:otpanda_client/browser_account_page.dart';
import 'package:otpanda_client/native/android_adapters.dart';
import 'package:otpanda_client/native/android_logout_journal.dart';
import 'package:otpanda_client/native/android_logout_fixture_http.dart';
import 'package:otpanda_client/native/native_auth.dart';
import 'package:otpanda_client/native/native_bridge.dart';
import 'package:otpanda_client/native/native_logout_recovery.dart';
import 'package:otpanda_client/native/native_passkey.dart';
import 'package:otpanda_client/native/native_root_io.dart';
import 'package:otpanda_client/native/native_workspace_admission.dart';
import 'package:otpanda_client/offline_totp/android_seed_custody.dart';
import 'package:otpanda_client/offline_totp/native_offline_workspace_runtime.dart';
import 'package:otpanda_client/offline_totp/seed_sync_channel.dart';

import 'support/android_logout_fixture_control.dart';

const harness = String.fromEnvironment('HARNESS');
const phase = String.fromEnvironment('OTPANDA_LOGOUT_PHASE');
const interrupt = bool.fromEnvironment('OTPANDA_LOGOUT_TEST_INTERRUPT');
const redirectOrigin = 'https://otpanda-api.abrahammurciano.workers.dev';
const store = FixtureDeviceStore();
final seed = SeedSyncChannel(MethodChannel('app.otpanda/seed-custody'));
final admission = NativeWorkspaceAdmission();
final _picture = GlobalKey();

Widget installedRoot(
  FixturePasskey passkey, {
  FixturePasskey? signInPasskey,
  bool hold = false,
  bool holdGrantedStage = false,
}) => RepaintBoundary(
  key: _picture,
  child: buildAndroidLogoutQualificationRoot(
    passkey,
    fixtureSignInPasskey: signInPasskey,
    holdFixtureWriterClose: hold,
    holdFixtureGrantedSuccessorStage: holdGrantedStage,
  ),
);

Future<void> appEvidence(WidgetTester t, String stage) async {
  await t.pump(const Duration(milliseconds: 120));
  final boundary = _picture.currentContext?.findRenderObject();
  if (boundary is! RenderRepaintBoundary) return;
  final bytes = await t.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      return (await image.toByteData(format: ui.ImageByteFormat.png))?.buffer
          .asUint8List();
    } finally {
      image.dispose();
    }
  });
  if (bytes == null) return;
  final data = base64Encode(bytes), pieces = (data.length / 800).ceil();
  for (var i = 0; i < pieces; i++) {
    print(
      'SHOTPART:$stage:$i:$pieces:${data.substring(i * 800, (i + 1) * 800 > data.length ? data.length : (i + 1) * 800)}',
    );
  }
}

class FixtureDeviceStore implements NativeSecureStore {
  const FixtureDeviceStore();
  @override
  Future<String?> readDeviceId() =>
      nativeChannel.invokeMethod<String>('readDeviceId');
  @override
  Future<void> writeDeviceId(String id) =>
      nativeChannel.invokeMethod('writeDeviceId', {'id': id});
  @override
  Future<void> clear() => throw StateError('test never clears a registration');
}

class FixtureGoogle implements GoogleIdTokenSource {
  @override
  bool get available => false;
  @override
  Future<String?> idToken({required String nonce}) async => null;
}

Future<Map<String, dynamic>> fixture(
  String method,
  String path, [
  Object? payload,
]) => logoutFixtureControl(harness, method, path, payload);

class FixtureBrowser implements BrowserHandoff {
  @override
  Future<Uri?> run(Uri url) async {
    final p = Uri.splitQueryString(url.fragment);
    final result = await fixture('POST', 'mint', {'challenge': p['c']});
    return Uri.parse(
      '$redirectOrigin/app-return#code=${Uri.encodeQueryComponent(result['code'] as String)}&state=${Uri.encodeQueryComponent(p['s']!)}',
    );
  }
}

class FixturePasskey implements PasskeyAssertionSource {
  int calls = 0;
  @override
  bool get available => true;
  @override
  Future<String?> get(String json) async {
    calls++;
    final options = jsonDecode(json) as Map<String, dynamic>;
    print('LOGOUT_FIXTURE passkey source received a checked challenge');
    final result = await fixture('POST', 'logout-assertion', {
      'challenge': options['challenge'],
    });
    if (result['assertion'] is! Map) {
      throw StateError('fixture returned no assertion');
    }
    print('LOGOUT_FIXTURE passkey assertion received from loopback');
    return jsonEncode(result['assertion']);
  }
}

Future<String> signInFixture() async {
  final local = AndroidLogoutFixtureHttp(harness);
  try {
    await NativeAuth(
      post: local.auth,
      keystore: AndroidKeystoreAdapter(),
      browser: FixtureBrowser(),
      google: FixtureGoogle(),
      store: store,
      apiOrigin: redirectOrigin,
      launchUrl: (c, s) => Uri.parse(
        'https://harness.invalid/#c=${Uri.encodeQueryComponent(c)}&s=${Uri.encodeQueryComponent(s)}',
      ),
    ).signInWithBrowser();
    return (await store.readDeviceId())!;
  } finally {
    local.close();
  }
}

/// The switch the row shows while nothing is running. While a setup runs the
/// row swaps it for a spinner and drops the key, so a missing switch means
/// "not settled yet", never a failure: reading it directly threw "No element"
/// in CI the moment the row went busy.
bool? toggleReadsOn(WidgetTester t) {
  final found = find.byKey(const Key('offline-setting-toggle'));
  if (found.evaluate().isEmpty) return null;
  return t.widget<SwitchListTile>(found).value;
}

/// True once the row shows an interactive switch again.
bool? toggleIsInteractive(WidgetTester t) {
  final found = find.byKey(const Key('offline-setting-toggle'));
  if (found.evaluate().isEmpty) return null;
  return t.widget<SwitchListTile>(found).onChanged != null ? true : null;
}

Future<T> until<T>(
  WidgetTester t,
  Future<T?> Function() poll,
  String description, {
  Duration timeout = const Duration(seconds: 40),
}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    await t.pump(const Duration(milliseconds: 100));
    final result = await t.runAsync(poll);
    if (result != null) return result;
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 180)),
    );
  }
  fail('Never observed $description');
}

Future<void> visible(
  WidgetTester t,
  Finder finder, {
  Duration timeout = const Duration(seconds: 40),
}) async {
  await until(
    t,
    () async => finder.evaluate().isNotEmpty ? true : null,
    finder.toString(),
    timeout: timeout,
  );
}

/// Scrolls the settings page until [target] is built and on screen. The page is
/// long and lazy, so a widget below the fold is not in the tree at all until it
/// is scrolled into range.
Future<void> revealInSettings(
  WidgetTester t,
  Finder target, {
  Duration timeout = const Duration(seconds: 60),
}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    await t.pump(const Duration(milliseconds: 100));
    if (target.evaluate().isNotEmpty) {
      await t.ensureVisible(target);
      await t.pump(const Duration(milliseconds: 100));
      return;
    }
    final scrollable = find.byType(Scrollable);
    if (scrollable.evaluate().isEmpty) {
      await t.pump(const Duration(milliseconds: 200));
      continue;
    }
    await t.drag(scrollable.first, const Offset(0, -280));
    await t.pump(const Duration(milliseconds: 200));
  }
  // Name what is actually on screen: guessing at this page has cost several runs.
  final keys = t.allWidgets
      .map((w) => w.key)
      .whereType<Key>()
      .map((k) => k.toString())
      .toList();
  final types = t.allWidgets
      .map((w) => w.runtimeType.toString())
      .toSet()
      .toList();
  debugPrint('QUALIFICATION settings keys: ${keys.take(60).toList()}');
  debugPrint('QUALIFICATION settings types: ${types.take(60).toList()}');
  fail('Never observed $target');
}

/// Taps an app-bar back control by its tooltip. The tooltip's own render box is
/// a proxy, and a tap at its centre lands on the app bar behind it (hit-test
/// warning in CI), so tap the button that carries it, or the arrow icon.
/// What the tree actually holds at the moment a Settings back control is
/// needed: how many exist, how many can be tapped, and where the first one
/// claims to be. The full tree dump is too long for the CI log, so this is the
/// evidence that survives (#765).
void dumpBackControls(WidgetTester t) {
  // What is over the app bar: a dialog's barrier, or Settings' own route
  // barrier. `dismissible` says whether tapping it closes the thing on top.
  final barriers = find.byType(ModalBarrier).evaluate().toList();
  debugPrint('LOGOUT_QUALIFICATION modal barriers: ${barriers.length}');
  for (final e in barriers) {
    final b = e.widget as ModalBarrier;
    final ro = e.renderObject;
    var rect = 'no box';
    if (ro is RenderBox && ro.hasSize && ro.attached) {
      final o = ro.localToGlobal(Offset.zero);
      rect =
          '(${o.dx.toStringAsFixed(1)}, ${o.dy.toStringAsFixed(1)}) '
          '${ro.size.width.toStringAsFixed(1)}x${ro.size.height.toStringAsFixed(1)}';
    }
    debugPrint(
      'LOGOUT_QUALIFICATION   barrier dismissible=${b.dismissible} '
      'color=${b.color} at $rect',
    );
  }
  for (final tooltip in [
    'Back to settings',
    'Back to account and security',
    'Back to codes',
  ]) {
    final all = find.byTooltip(tooltip);
    final present = all.evaluate().length;
    final tappable = all.hitTestable().evaluate().length;
    var where = 'none';
    if (present > 0) {
      final ro = all.evaluate().first.renderObject;
      if (ro is RenderBox && ro.hasSize && ro.attached) {
        final o = ro.localToGlobal(Offset.zero);
        where =
            '(${o.dx.toStringAsFixed(1)}, ${o.dy.toStringAsFixed(1)}) '
            '${ro.size.width.toStringAsFixed(1)}x${ro.size.height.toStringAsFixed(1)}';
      } else {
        where = 'no attached render box';
      }
    }
    debugPrint(
      'LOGOUT_QUALIFICATION "$tooltip": present=$present tappable=$tappable at $where',
    );
    if (present > 0) {
      final ro = all.evaluate().first.renderObject;
      if (ro is RenderBox && ro.hasSize && ro.attached) {
        final centre = ro.localToGlobal(ro.size.center(Offset.zero));
        // What a tap at that point actually lands on: the app bar, a barrier,
        // or the button itself.
        final path = t.hitTestOnBinding(centre).path;
        debugPrint(
          'LOGOUT_QUALIFICATION   tap at (${centre.dx.toStringAsFixed(1)}, '
          '${centre.dy.toStringAsFixed(1)}) hits: '
          '${path.take(4).map((e) => e.target.runtimeType).join(' > ')}',
        );
      }
    }
  }
}

/// The back control the user can actually tap right now. A background route
/// keeps its widgets, so `find.byTooltip` can match an app bar that is not on
/// top: tapping that one lands on the app bar behind it and does nothing, which
/// is how the Settings hub became unreachable (#765).
Finder? tappableBackControl(String tooltip) {
  final tip = find.byTooltip(tooltip).hitTestable();
  if (tip.evaluate().isEmpty) return null;
  final button = find
      .ancestor(of: tip.first, matching: find.byType(IconButton))
      .hitTestable();
  return button.evaluate().isNotEmpty ? button.first : tip.first;
}

/// A dialog or sheet above Settings owns the whole screen, app bar included:
/// its barrier takes the tap, so the back control exists but cannot be hit.
/// The system back closes the modal on top, not the page under it.
Future<void> dismissModalIfAny(WidgetTester t) async {
  if (find.byType(ModalBarrier).evaluate().isEmpty) return;
  final texts = find
      .byType(Text)
      .evaluate()
      .map((e) => (e.widget as Text).data)
      .whereType<String>()
      .toList();
  // Settings is itself a modal route, so its own barrier (not dismissible, no
  // scrim) must be left alone: popping it closes Settings. A dialog over it has
  // a dismissible scrim, and tapping that scrim is the app's own way to close
  // it, which is what leaves the app bar tappable again.
  final dismissible = find
      .byType(ModalBarrier)
      .evaluate()
      .any((e) => (e.widget as ModalBarrier).dismissible);
  if (!dismissible) return;
  debugPrint(
    'LOGOUT_QUALIFICATION a dialog is above Settings, closing it: '
    '${texts.take(8).toList()}',
  );
  await t.tapAt(const Offset(20, 820));
  await t.pump(const Duration(milliseconds: 500));
}

/// Walks back to the Settings hub root, where sign-out is the footer. Closing
/// the passkeys modal can already leave the hub showing, in which case there is
/// no back control left to tap: that is the destination, not a failure.
Future<void> backToSettingsHub(WidgetTester t) async {
  for (var step = 0; step < 3; step++) {
    await dismissModalIfAny(t);
    final target =
        tappableBackControl('Back to settings') ??
        tappableBackControl('Back to account and security');
    if (target == null) return;
    await t.tap(target);
    await t.pump(const Duration(milliseconds: 500));
  }
}

Future<void> tapBackControl(WidgetTester t, String tooltip) async {
  await dismissModalIfAny(t);
  if (find.byTooltip(tooltip).evaluate().isEmpty) {
    // Nothing to go back from: the page it leads to is already showing. The
    // caller's own assertion decides whether that is where it needed to be.
    debugPrint('LOGOUT_QUALIFICATION no "$tooltip" control to tap');
    return;
  }
  final target =
      tappableBackControl(tooltip) ??
      (find.byIcon(Icons.arrow_back).hitTestable().evaluate().isNotEmpty
          ? find.byIcon(Icons.arrow_back).hitTestable().first
          : null);
  if (target == null) {
    // Leave evidence rather than another guess.
    debugPrint('LOGOUT_QUALIFICATION "$tooltip" exists but cannot be tapped');
    dumpBackControls(t);
    return;
  }
  await t.tap(target);
  await t.pump(const Duration(milliseconds: 400));
}

Future<void> openSettings(WidgetTester t) async {
  final settings = find.byTooltip('Account & security');
  await visible(t, settings);
  await t.tap(settings);
  final signOut = find.byKey(const Key('browser-sign-out'));
  // Sign-out is the hub's own footer. Settings reopens on the category it was
  // last left on, and that page has no footer, so walk back to the hub root.
  // Use the app's own control ("Back to settings", or "Back to account and
  // security" from the passkeys page): the system back button pops the whole
  // Settings route, because the hub's route is parent controlled (#765).
  for (var step = 0; step < 3 && signOut.evaluate().isEmpty; step++) {
    await dismissModalIfAny(t);
    // Tap the control on the route that is on top, not a leftover one from a
    // background route: the app's own control is the only way back to the hub.
    final target =
        tappableBackControl('Back to settings') ??
        tappableBackControl('Back to account and security');
    if (target == null) break;
    await t.tap(target);
    await t.pump(const Duration(milliseconds: 600));
  }
  if (signOut.evaluate().isEmpty) {
    debugPrint(
      'LOGOUT_QUALIFICATION settings hub footer unreachable after three back steps',
    );
    dumpBackControls(t);
  }
  await revealInSettings(t, signOut);
}

Future<void> openOfflineSwitch(WidgetTester t) async {
  final settings = find.byTooltip('Account & security');
  await visible(t, settings);
  await t.tap(settings);
  final account = find.text('Account & security');
  await visible(t, account);
  await t.tap(account.first);
  await revealInSettings(t, find.byKey(const Key('offline-setting-toggle')));
}

String _fixtureCode(int periodStartMs) {
  // Independent expected value for the fixture's fictional enrollment only.
  final counter = ByteData(8)..setUint64(0, periodStartMs ~/ 30000);
  final mac = Hmac(
    sha1,
    List<int>.filled(20, 42),
  ).convert(counter.buffer.asUint8List()).bytes;
  final offset = mac.last & 15;
  final value =
      ((mac[offset] & 127) << 24) |
      (mac[offset + 1] << 16) |
      (mac[offset + 2] << 8) |
      mac[offset + 3];
  return (value % 1000000).toString().padLeft(6, '0');
}

Future<void> checkSuccessorOffline(
  WidgetTester t,
  String owner,
  String seedEntry,
  NativeWorkspaceScope fresh,
  AndroidSeedCustody custody,
) async {
  await backToSettingsHub(t);
  await tapBackControl(t, 'Back to codes');
  final label = find.text('Fictional authenticator');
  await visible(t, label);
  expect(label, findsOneWidget);
  final authenticator = find
      .ancestor(of: label, matching: find.byType(Card))
      .first;
  await visible(t, authenticator);

  int now() => DateTime.now().millisecondsSinceEpoch;
  await until(
    t,
    () async => now() % 30000 < 7000 ? true : null,
    'early disposable TOTP period before cutting backend replies',
  );
  expect(await fixture('POST', 'successor-outage', {'pid': pid}), {
    'unavailable': true,
  });
  final transport = AndroidLogoutFixtureHttp(harness);
  try {
    final probe = await transport.bearer(
      'GET',
      '/v1/manage/session',
      bearer: 'synthetic-outage-probe',
    );
    expect(probe.status, 503);
  } finally {
    transport.close();
  }
  final cut = now();
  expect(
    cut % 30000,
    lessThan(12000),
    reason: 'backend cut must precede any next-period warm-up',
  );
  final firstPeriod = (cut ~/ 30000 + 1) * 30000;
  final previous = _fixtureCode(firstPeriod - 30000);
  // Adjacent six-digit values can legally coincide. If so, observe the
  // following period instead of mistaking old digits for fresh generation.
  bool distinct(String digits) => digits != previous && digits != '123456';
  final period = distinct(_fixtureCode(firstPeriod))
      ? firstPeriod
      : firstPeriod + 30000;
  final expected = _fixtureCode(period);
  expect(
    distinct(expected),
    isTrue,
    reason: 'the observed period must have distinguishable fixture digits',
  );
  final digits = find.descendant(
    of: authenticator,
    matching: find.text('${expected.substring(0, 3)} ${expected.substring(3)}'),
  );
  await until(
    t,
    () async =>
        now() >= period &&
            now() < period + 30000 &&
            digits.evaluate().isNotEmpty
        ? true
        : null,
    'new synthetic TOTP rendered after loopback backend became unavailable',
    timeout: const Duration(seconds: 75),
  );

  // The UI check above is independent of this read-only native verification.
  final entry = (await custody.readCatalog(owner)).entries.singleWhere(
    (entry) => entry.entryId == seedEntry && entry.epoch == fresh.epoch,
  );
  final native = await custody.generate(
    ownerId: owner,
    entryId: seedEntry,
    seedVersion: entry.seedVersion,
    unixSeconds: period ~/ 1000,
  );
  expect(
    native == expected,
    isTrue,
    reason:
        'native successor generation matches the independent fixture period',
  );
  expect((await admission.discover())?.same(fresh), isTrue);
  print('LOGOUT_QUALIFICATION successor next-period local code verified');
}

Future<void> checkCountedSignOutWarning(
  WidgetTester t,
  Finder signOut,
  String entryId,
  NativeWorkspaceScope old,
) async {
  final page = find
      .ancestor(of: signOut, matching: find.byType(BrowserAccountPage))
      .first;
  final bridge =
      t.widget<BrowserAccountPage>(page).bridge as NativeSessionBridge;
  final fixtureRoot = t.widget<RepaintBoundary>(find.byKey(_picture)).child!;
  final dynamic boot = t.state(find.byWidget(fixtureRoot));
  final runtime = boot.offlineRuntime as NativeOfflineWorkspaceRuntime;
  await until(
    t,
    () async =>
        runtime.syncStore?.incarnations()[entryId] != null ? true : null,
    'authenticated fixture metadata bootstrap before queueing edits',
  );
  expect(bridge.unsyncedCount, 0);
  expect(await fixture('POST', 'hold-queued-work', {'pid': pid}), {
    'held': true,
  });
  // Exercise the app's actual normal rename/account-edit fallback and
  // encrypted workspace queue. Do not seed the count or write the DB here.
  expect(
    await t.runAsync(() async {
      await bridge.renameEntry(entryId, 'Pending fictional label');
      await bridge.updateAccount(entryId, 'pending@example.test');
      return true;
    }),
    isTrue,
  );
  Map<String, Map<String, Object?>> exactPending() {
    expect(bridge.unsyncedCount, 2);
    final pending = runtime.syncStore?.pending();
    expect(pending, hasLength(2));
    expect(pending!.every((edit) => edit.entryId == entryId), isTrue);
    return {for (final edit in pending) edit.field: edit.toJson()};
  }

  final originalPending = exactPending();
  expect(
    {
      for (final field in originalPending.entries)
        field.key: field.value['value'],
    },
    {'label': 'Pending fictional label', 'account': 'pending@example.test'},
  );
  final title = find.text('Some changes have not synced');
  final count = find.textContaining('2 changes made on this device');
  final keep = find.byKey(const Key('signout-keep'));
  final discard = find.byKey(const Key('signout-discard'));

  Future<void> proveNothingSent() async {
    final baseline = await fixture('GET', 'logout-baseline');
    expect(baseline['logoutRequests'], 0);
    expect(baseline['confirmed'], isFalse);
    expect(
      equals(originalPending).matches(exactPending(), {}),
      isTrue,
      reason: 'same queued edit values, scopes and operation stamps retained',
    );
    await admission.requireBoundSession(old);
    expect(File(old.path).existsSync(), isTrue);
  }

  await t.tap(signOut.hitTestable());
  await visible(t, title);
  expect(count, findsOneWidget);
  await proveNothingSent();
  await appEvidence(t, 'counted-pending-work-warning');
  await t.tap(keep);
  await until(
    t,
    () async => title.evaluate().isEmpty ? true : null,
    'cancelled sign-out warning closes without sign-out',
  );
  await proveNothingSent();
  await t.tap(signOut.hitTestable());
  await visible(t, title);
  expect(count, findsOneWidget);
  await proveNothingSent();
  await t.tap(discard);
}

void expectOldWorkspaceFilesAbsent(String old) {
  for (final suffix in ['', '-wal', '-shm', '-journal']) {
    expect(
      FileSystemEntity.typeSync('$old$suffix', followLinks: false),
      FileSystemEntityType.notFound,
      reason: 'exact old database${suffix.isEmpty ? '' : ' $suffix'} removed',
    );
  }
}

Future<void> phaseComplete() async {
  expect(
    await fixture('POST', 'finish-witness', {'pid': pid, 'phase': phase}),
    {'isolated': true},
  );
  print('LOGOUT_QUALIFICATION $phase complete');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('installed Settings logout and automatic fresh setup: $phase', (
    t,
  ) async {
    expect(Platform.isAndroid, isTrue);
    expect(Uri.parse(harness).host, '127.0.0.1');
    expect(harness, apiOrigin);
    expect(const bool.fromEnvironment('OTPANDA_LOGOUT_QUALIFICATION'), isTrue);
    expect(
      const bool.fromEnvironment('OTPANDA_LOGOUT_NETWORK_ISOLATED'),
      isTrue,
    );
    expect(
      await fixture('POST', 'launch-witness', {'pid': pid, 'phase': phase}),
      {'isolated': true},
    );
    expect(await fixture('GET', 'health'), {'ok': true});
    final passkey = FixturePasskey();
    final seeded = await fixture('POST', 'seed');
    final owner = seeded['ownerId'] as String,
        seedEntry = seeded['totpEntry'] as String;
    final custody = AndroidSeedCustody();
    final toggle = find.byKey(const Key('offline-setting-toggle'));
    await t.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => t.binding.setSurfaceSize(null));
    if (phase == 'cleanup') {
      expect(await store.readDeviceId(), isNull, reason: 'fresh emulator app');
      final device = (await t.runAsync(signInFixture))!;
      await t.pumpWidget(installedRoot(passkey, hold: interrupt));
      await visible(t, find.text('123 456'));
      final old = await until(t, () async {
        try {
          return await admission.discover();
        } on NativeWorkspaceBootstrapPending {
          return null;
        }
      }, 'old native workspace');
      expect(File(old.path).existsSync(), isTrue);
      await openOfflineSwitch(t);
      await until(
        t,
        () async => toggleIsInteractive(t),
        'enabled initial setup',
      );
      if (!t.widget<SwitchListTile>(toggle).value) await t.tap(toggle);
      late final SeedEnrollmentJournal enrollment;
      try {
        enrollment = await until(t, () async {
          final journal = await seed.enrollmentJournal(owner);
          return journal?.phase == SeedEnrollmentPhase.confirmed
              ? journal
              : null;
        }, 'original native seed enrollment');
      } catch (_) {
        await appEvidence(t, 'enrollment-failure');
        rethrow;
      }
      expect(enrollment.installId, old.install);
      await until(t, () async {
        final catalog = await custody.readCatalog(owner);
        return catalog.entries.any(
              (entry) => entry.entryId == seedEntry && entry.epoch == old.epoch,
            )
            ? true
            : null;
      }, 'old native custody holds the synthetic authenticator seed');
      await fixture('POST', 'logout-baseline', {
        'device': device,
        'namespace': old.namespace,
        'epoch': old.epoch,
        'oldPath': old.path,
      });
      await until(t, () async {
        try {
          await admission.requireBoundSession(old);
          return true;
        } on PlatformException catch (error) {
          if (error.code == 'SESSION_MISMATCH') return null;
          rethrow;
        }
      }, 'exact live native workspace session binding');
      await tapBackControl(t, 'Back to settings');
      final signOut = find.byKey(const Key('browser-sign-out'));
      await revealInSettings(t, signOut);
      await until(t, () async {
        final target = signOut.hitTestable();
        return target.evaluate().isNotEmpty &&
                t.widget<OutlinedButton>(target).onPressed != null
            ? true
            : null;
      }, 'actual Settings sign-out button enabled and visible');
      if (interrupt) {
        await t.tap(signOut.hitTestable());
        final discard = find.byKey(const Key('signout-discard'));
        await t.pump(const Duration(milliseconds: 500));
        if (discard.evaluate().isNotEmpty) await t.tap(discard);
      } else {
        await checkCountedSignOutWarning(
          t,
          signOut,
          seeded['entryId'] as String,
          old,
        );
      }
      if (interrupt) {
        await visible(
          t,
          find.text('Signed out. Local cleanup is still pending.'),
        );
        expect((await fixture('GET', 'logout-baseline'))['confirmed'], isTrue);
        await until(t, () async {
          const journal = ProtectedNativeLogoutJournal(
            AndroidProtectedLogoutJournalCell(),
          );
          final proof = await journal.read();
          return proof?.phase == LogoutJournalPhase.confirmed &&
                  await admission.discover() == null
              ? true
              : null;
        }, 'sealed confirmation and native workspace denial');
        expect(
          File(old.path).existsSync(),
          isTrue,
          reason: 'file kept until writer closes',
        );
        await appEvidence(t, 'confirmed-pending');
        await phaseComplete();
        return;
      }
      try {
        final didSignOut = await until(t, () async {
          if (find
              .text('Could not confirm sign-out. Your offline copy was kept.')
              .evaluate()
              .isNotEmpty) {
            return false;
          }
          return find.byType(AuthEntry).evaluate().isNotEmpty ? true : null;
        }, 'signed-out AuthEntry');
        expect(
          didSignOut,
          isTrue,
          reason: 'protected sign-out remained unconfirmed',
        );
      } catch (_) {
        await appEvidence(t, 'ordinary-failure');
        rethrow;
      }
      await appEvidence(t, 'ordinary-signed-out');
      final cleared = await fixture('GET', 'logout-baseline');
      expect(cleared['confirmed'], isTrue);
      expect(cleared['logoutRequests'], 1);
      // The teardown after the sign-out finishes on its own; wait for it rather
      // than reading once and catching it mid-flight.
      await until(t, () async {
        const cell = AndroidProtectedLogoutJournalCell();
        return await cell.read() == null ? true : null;
      }, 'sealed logout journal cleared');
      await until(
        t,
        () async => await store.readDeviceId() == null ? true : null,
        'device id cleared',
      );
      await until(
        t,
        () async => await admission.discover() == null ? true : null,
        'native workspace admission gone',
      );
      await until(
        t,
        () async => await seed.enrollmentJournal(owner) == null ? true : null,
        'seed enrollment gone',
      );
      await until(t, () async {
        return (await custody.readCatalog(owner)).entries.isEmpty ? true : null;
      }, 'seed custody catalog empty');
      expectOldWorkspaceFilesAbsent(old.path);
      await phaseComplete();
    } else if (phase == 'fresh') {
      // What he asked for, on a fresh install with nothing done by hand: setup
      // starts by itself, the progress shows at the top of the Codes page, the
      // toggle reads on and cycles, and no not-ready card is left behind.
      expect(await store.readDeviceId(), isNull, reason: 'fresh emulator app');
      // Sign in the way he does: a passkey on the device, through the app's own
      // sign-in screen. Never the browser path, which his build does not have.
      final signInPasskey = FixturePasskey();
      await t.pumpWidget(installedRoot(passkey, signInPasskey: signInPasskey));
      final signIn = find.text('Sign in with a passkey');
      await visible(t, signIn);
      await t.tap(signIn);
      final device = await until(
        t,
        store.readDeviceId,
        'passkey sign-in on a fresh install',
      );
      expect(device, isNotEmpty);
      await appEvidence(t, 'fresh-after-signin');
      var sawDialog = false, sawProgress = false;
      await until(t, () async {
        if (find
            .byKey(const Key('offline-setup-dialog'))
            .evaluate()
            .isNotEmpty) {
          sawDialog = true;
        }
        if (find.byKey(const Key('offline-setup-card')).evaluate().isNotEmpty) {
          sawProgress = true;
        }
        return sawProgress ? true : null;
      }, 'automatic setup progress at the top of the Codes page');
      await appEvidence(t, 'fresh-progress-card');
      await until(t, () async {
        final journal = await seed.enrollmentJournal(owner);
        return journal?.phase == SeedEnrollmentPhase.confirmed ? true : null;
      }, 'automatic native enrollment with no prompt');
      await until(t, () async {
        final catalog = await custody.readCatalog(owner);
        return catalog.entries.any((entry) => entry.entryId == seedEntry)
            ? true
            : null;
      }, 'codes pulled into local custody');
      await until(
        t,
        () async =>
            find.byKey(const Key('offline-not-ready')).evaluate().isEmpty,
        'no not-ready card left on the Codes page',
      );
      await appEvidence(t, 'fresh-codes-ready');
      expect(
        sawDialog,
        isFalse,
        reason: 'automatic setup never shows a dialog',
      );
      await openOfflineSwitch(t);
      await until(
        t,
        () async => toggleReadsOn(t) == true ? true : null,
        'toggle reads on',
      );
      await appEvidence(t, 'fresh-toggle-on');
      await t.tap(toggle);
      // Turning off asks first, because it deletes the local copies.
      final confirmOff = find.byKey(const Key('offline-off-confirm'));
      await visible(t, confirmOff);
      await appEvidence(t, 'fresh-toggle-off-confirm');
      await t.tap(confirmOff);
      await until(
        t,
        () async => toggleReadsOn(t) == false ? true : null,
        'toggle turns off',
      );
      await appEvidence(t, 'fresh-toggle-off');
      // The disable's own work still holds the row: wait for it to hand the
      // switch back before tapping, or the tap lands on a row that ignores it.
      await until(t, () async => toggleIsInteractive(t), 'row ready to enable');
      await t.tap(toggle);
      // From the tap to the switch reading on, the row must stay in its loading
      // state. It used to fall back to the off switch between the passkey check
      // and the setup dialog (his report, Dec 31), so watch for that.
      await t.pump(const Duration(milliseconds: 400));
      var sawOffWhileEnabling = false;
      // The setup dialog is the one he starts himself, and a1.46 lost it: a
      // routine pull that finished at the same moment cleared his request, so
      // the manual setup ran as if nobody had asked. Watch for the dialog while
      // the switch is coming on.
      var sawSetupDialog = false;
      // The dialog opens on the tap, so it is up while the passkey prompt is
      // still waiting. It must not show the previous run's outcome there: his
      // a1.50 report was "Offline codes are ready" before anything was set up.
      var sawReadyBeforeSetup = false;
      // Manual enable keeps the live passkey check he asked to keep, then runs a
      // full setup again, so this leg is slower than the automatic one.
      await until(
        t,
        () async {
          if (!sawSetupDialog &&
              find
                  .byKey(const Key('offline-setup-dialog'))
                  .evaluate()
                  .isNotEmpty) {
            sawSetupDialog = true;
            if (find.text('Offline codes are ready').evaluate().isNotEmpty) {
              sawReadyBeforeSetup = true;
            }
          }
          final reads = toggleReadsOn(t);
          if (reads == false) sawOffWhileEnabling = true;
          return reads == true ? true : null;
        },
        'toggle turns back on',
        timeout: const Duration(seconds: 120),
      );
      expect(
        sawOffWhileEnabling,
        isFalse,
        reason: 'the switch stayed loading from the tap until it read on',
      );
      expect(
        sawSetupDialog,
        isTrue,
        reason: 'a manual enable shows the setup dialog he asked for',
      );
      expect(
        sawReadyBeforeSetup,
        isFalse,
        reason: 'the dialog says it is setting up, not the last run\'s outcome',
      );
      await appEvidence(t, 'fresh-toggle-on-again');
      // He reported that the "Works offline" tag in the sessions list only
      // appeared after leaving Settings and coming back. The setup has just
      // finished on this page, so the tag has to be here without a reload.
      await until(
        t,
        () async =>
            find.text('Works offline').evaluate().isNotEmpty ? true : null,
        'works offline tag right after the setup, without leaving the page',
        timeout: const Duration(seconds: 30),
      );
      await appEvidence(t, 'fresh-works-offline-tag');
      print('LOGOUT_QUALIFICATION fresh complete');
    } else if (phase == 'recover') {
      expect(interrupt, isTrue);
      final baseline = await fixture('GET', 'logout-baseline');
      expect(baseline['confirmed'], isTrue);
      const sealed = ProtectedNativeLogoutJournal(
        AndroidProtectedLogoutJournalCell(),
      );
      final prior = await sealed.read();
      expect(prior?.phase, LogoutJournalPhase.confirmed);
      expect(prior?.workspace.device, baseline['device']);
      expect(prior?.workspace.epoch, baseline['epoch']);
      expect(prior?.workspace.owner, owner);
      final oldPath = baseline['oldPath'] as String;
      final oldMatch = RegExp(
        r'^/data/(?:user/[0-9]+|data)/app\.otpanda/no_backup/otpanda-workspace-v1/([0-9a-f]{64})\.db$',
      ).firstMatch(oldPath);
      final oldFile = oldMatch?.group(1);
      expect(
        oldMatch?.group(0) == oldPath &&
            oldFile != null &&
            baseline['namespace'] == 'ws-${oldFile.substring(0, 48)}',
        isTrue,
        reason: 'old path matches original Android fixture namespace',
      );
      expect(
        FileSystemEntity.typeSync(oldPath, followLinks: false),
        FileSystemEntityType.file,
        reason: 'old database is still present before app-root recovery',
      );
      expect(await admission.discover(), isNull);
      await t.pumpWidget(installedRoot(passkey));
      await visible(t, find.byType(AuthEntry));
      expect(await const AndroidProtectedLogoutJournalCell().read(), isNull);
      expect(await store.readDeviceId(), isNull);
      expect(await admission.discover(), isNull);
      expect(await seed.enrollmentJournal(owner), isNull);
      expect((await custody.readCatalog(owner)).entries, isEmpty);
      expectOldWorkspaceFilesAbsent(oldPath);
      await appEvidence(t, 'recovered-signed-out');
      await phaseComplete();
    } else if (phase == 'restart' || phase == 'resume') {
      // Before sign-in or mount, independently verify both real app digit
      // routes are unavailable even though the synthetic backend is online.
      final transport = AndroidLogoutFixtureHttp(harness);
      try {
        for (final route in ['/v1/manage/totp-code', '/v1/manage/totp-codes']) {
          final reply = await transport.bearer(
            'GET',
            route,
            bearer: 'synthetic-digit-probe',
          );
          expect(reply.status, 503);
          expect(jsonDecode(reply.body), {
            'error': 'disposable_totp_digits_unavailable',
          });
        }
      } finally {
        transport.close();
      }
      print(
        'LOGOUT_QUALIFICATION successor server digit routes unavailable before mount',
      );
      final baseline = await fixture('GET', 'logout-baseline');
      expect(baseline['confirmed'], isTrue);
      final signInPasskey = FixturePasskey();
      final holdGrantedStage = phase == 'restart' && interrupt;
      final String successor;
      String? retainedKeyId;
      if (phase == 'restart') {
        expect(await store.readDeviceId(), isNull);
        expect(await admission.discover(), isNull);
        expect(await seed.enrollmentJournal(owner), isNull);
        expect((await custody.readCatalog(owner)).entries, isEmpty);
        await t.pumpWidget(
          installedRoot(
            passkey,
            signInPasskey: signInPasskey,
            holdGrantedStage: holdGrantedStage,
          ),
        );
        final signIn = find.text('Sign in with a passkey');
        await visible(t, signIn);
        await t.tap(signIn);
        successor = await until(
          t,
          store.readDeviceId,
          'new passkey registration',
        );
      } else {
        final exact = await fixture('GET', 'grant-boundary');
        successor = exact['deviceId'] as String;
        retainedKeyId = exact['keyId'] as String;
        final journal = await seed.enrollmentJournal(owner);
        expect(await store.readDeviceId(), successor);
        expect(journal?.phase, SeedEnrollmentPhase.confirmed);
        expect(journal?.keyId, retainedKeyId);
        expect(await admission.discover(), isNull);
        await t.pumpWidget(
          installedRoot(passkey, signInPasskey: signInPasskey),
        );
      }
      expect(successor, isNot(baseline['device']));
      await visible(t, find.text('123 456'));
      if (holdGrantedStage) {
        final confirmed = await until(t, () async {
          final journal = await seed.enrollmentJournal(owner);
          return journal?.phase == SeedEnrollmentPhase.confirmed
              ? journal
              : null;
        }, 'native confirmation durable before admitting a new workspace');
        expect(await admission.discover(), isNull);
        expect(signInPasskey.calls, 1);
        expect(passkey.calls, 0);
        expect(
          await fixture('POST', 'grant-boundary', {
            'deviceId': successor,
            'keyId': confirmed.keyId,
          }),
          {'recorded': true},
        );
        print(
          'LOGOUT_QUALIFICATION fresh grant confirmed, successor admission deliberately held',
        );
        await phaseComplete();
        return;
      }
      final fresh = await until(
        t,
        () async {
          try {
            return await admission.discover();
          } on NativeWorkspaceBootstrapPending {
            return null;
          }
        },
        'automatic fresh successor native workspace without a Settings action',
      );
      await openOfflineSwitch(t);
      expect(fresh.namespace, isNot(baseline['namespace']));
      expect(fresh.epoch, (baseline['epoch'] as int) + 1);
      expect(File(fresh.path).existsSync(), isTrue);
      expect(
        signInPasskey.calls,
        phase == 'resume' ? 0 : 1,
        reason:
            'initial sign-in once; interrupted admission resumes without it',
      );
      expect(
        passkey.calls,
        0,
        reason: 'offline setup uses the fresh sign-in grant',
      );
      final successorJournal = await seed.enrollmentJournal(owner);
      expect(successorJournal?.phase, SeedEnrollmentPhase.confirmed);
      if (retainedKeyId != null) expect(successorJournal?.keyId, retainedKeyId);
      await until(t, () async {
        final catalog = await custody.readCatalog(owner);
        return catalog.entries.any(
              (entry) =>
                  entry.entryId == seedEntry && entry.epoch == fresh.epoch,
            )
            ? true
            : null;
      }, 'fresh synthetic seed pulled under only the successor epoch');
      expect(await store.readDeviceId(), successor);
      try {
        await until(
          t,
          () async => toggleReadsOn(t) == true ? true : null,
          'same open successor Settings switch turns on',
        );
      } catch (_) {
        await appEvidence(t, 'successor-settings-not-ready');
        rethrow;
      }
      await appEvidence(t, 'automatic-successor-on');
      await checkSuccessorOffline(t, owner, seedEntry, fresh, custody);
      await phaseComplete();
    } else {
      fail('Unrecognized isolated logout phase');
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
