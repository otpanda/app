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
const emptySetup = bool.fromEnvironment('OTPANDA_EMPTY_SETUP_QUALIFICATION');
const interrupt = bool.fromEnvironment('OTPANDA_LOGOUT_TEST_INTERRUPT');

const redirectOrigin = 'https://otpanda-api.abrahammurciano.workers.dev';
const store = FixtureDeviceStore();
final seed = SeedSyncChannel(MethodChannel('app.otpanda/seed-custody'));
final admission = NativeWorkspaceAdmission();
final _picture = GlobalKey();

/// Fixture-only delay before the guarded admission read, so this run can
/// observe the screen while authority is not yet available.
const holdBindingMs = int.fromEnvironment('OTPANDA_HOLD_BINDING_READ_MS');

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
    holdFixtureBindingRead: holdBindingMs > 0
        ? Duration(milliseconds: holdBindingMs)
        : null,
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

Future<void> visible(WidgetTester t, Finder finder) async {
  await until(
    t,
    () async => finder.evaluate().isNotEmpty ? true : null,
    finder.toString(),
  );
}

Future<void> openSettings(WidgetTester t) async {
  final settings = find.byTooltip('Account & security');
  await visible(t, settings);
  await t.tap(settings);
  await visible(t, find.byKey(const Key('browser-sign-out')));
}

Future<void> openOfflineSwitch(WidgetTester t) async {
  await openSettings(t);
  final account = find.text('Account & security');
  await visible(t, account);
  await t.tap(account.first);
  final toggle = find.byKey(const Key('offline-setting-toggle'));
  await visible(t, toggle);
  await t.ensureVisible(toggle);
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
  final accountBack = find.byTooltip('Back to settings');
  await visible(t, accountBack);
  await t.tap(accountBack);
  final codesBack = find.byTooltip('Back to codes');
  await visible(t, codesBack);
  await t.tap(codesBack);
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
    // Which build this is, as allowlisted labels, so the evidence names the
    // fixture set instead of assuming it.
    final bool logoutFixture = const bool.fromEnvironment(
      'OTPANDA_LOGOUT_QUALIFICATION',
    );
    print(
      'FIXTURES ${jsonEncode({'logout_qualification': logoutFixture, 'empty_setup_qualification': emptySetup, 'atomic_offline_setup': const bool.fromEnvironment('OTPANDA_ATOMIC_OFFLINE_SETUP'), 'network_isolated': const bool.fromEnvironment('OTPANDA_LOGOUT_NETWORK_ISOLATED')})}',
    );
    expect(logoutFixture, isTrue);
    expect(
      const bool.fromEnvironment('OTPANDA_LOGOUT_NETWORK_ISOLATED'),
      isTrue,
    );
    expect(
      await fixture('POST', 'launch-witness', {'pid': pid, 'phase': phase}),
      {'isolated': true},
    );
    if (emptySetup) {
      expect(
        const bool.fromEnvironment('OTPANDA_ATOMIC_OFFLINE_SETUP'),
        isTrue,
        reason: 'test build must use the gated atomic setup flow',
      );
    }
    expect(await fixture('GET', 'health'), {'ok': true});
    final passkey = FixturePasskey();
    final seeded = await fixture('POST', 'seed');
    if (emptySetup) {
      expect(phase, 'cleanup');
      expect(seeded['entryCount'], 0);
      expect(await store.readDeviceId(), isNull);
      await t.runAsync(signInFixture);
      await t.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => t.binding.setSurfaceSize(null));
      try {
        await t.pumpWidget(installedRoot(passkey));
        await openOfflineSwitch(t);
        final toggle = find.byKey(const Key('offline-setting-toggle'));
        bool usable(bool expected) {
          if (toggle.evaluate().length != 1) return false;
          final tile = t.widget(toggle);
          if (tile is SwitchListTile) {
            return tile.onChanged != null && tile.value == expected;
          }
          final nested = find.descendant(
            of: toggle,
            matching: find.byType(Switch),
          );
          if (nested.evaluate().length != 1) return false;
          final control = t.widget<Switch>(nested);
          return control.onChanged != null && control.value == expected;
        }

        await until(
          t,
          () async => usable(false) ? true : null,
          'usable Off switch on empty synthetic account',
        );
        final dynamic setupBefore = t.state(
          find.byWidget(t.widget<RepaintBoundary>(find.byKey(_picture)).child!),
        );
        final int setupBeforeId = identityHashCode(setupBefore);
        await t.tap(toggle.hitTestable());
        await visible(t, find.text('Setting up offline codes'));
        await appEvidence(t, 'empty-setup-flow');
        const expected =
            'Offline setup is on. There are no authenticator codes to download yet.';
        final outcome = await until(t, () async {
          for (final message in [
            expected,
            "Couldn't confirm offline setup. Check the switch before trying again.",
            'This setup needs more keys than the current download can handle. No new offline keys were saved.',
          ]) {
            if (find.text(message).evaluate().isNotEmpty) return message;
          }
          return null;
        }, 'an atomic setup outcome');
        // Terminal-state evidence, test only: which gate behind the visible
        // outcome refused. Product code and the assertion are untouched.
        final dynamic setupBoot = t.state(
          find.byWidget(t.widget<RepaintBoundary>(find.byKey(_picture)).child!),
        );
        final dynamic setupEnrollment = setupBoot.offlineEnrollment;
        final String? setupOwner = setupEnrollment.owner as String?;
        final dynamic setupRuntime = setupBoot.offlineRuntime;
        // Journal read outcome, allowlisted categories only: no raw platform
        // text and no identifiers. "absent" means the host reports no active
        // journal, "present" carries the durable phase, and "failed_<kind>"
        // names the refusal class the channel itself exposes.
        var journalRead = 'absent';
        SeedEnrollmentJournal? setupJournal;
        try {
          if (setupOwner != null) {
            setupJournal =
                await (setupEnrollment.sync as dynamic).enrollmentJournal(
                  setupOwner,
                ) as SeedEnrollmentJournal?;
            if (setupJournal != null) journalRead = 'present';
          }
        } on SeedSyncFailure catch (f) {
          journalRead = 'failed_${f.kind.name}';
        } catch (_) {
          journalRead = 'failed_other';
        }
        final Map<String, Object?> terminal = {
          'visible_outcome': outcome == expected ? 'empty_enabled' : 'other',
          'owner_present': setupOwner != null,
          'local_authority': setupOwner == null
              ? false
              : setupEnrollment.hasLocalAuthority?.call(setupOwner) == true,
          'enrollment_confirmed': setupEnrollment.confirmed,
          'enrollment_enabled': setupEnrollment.enabled,
          'enrollment_busy': setupEnrollment.busy,
          'erase_unknown': setupEnrollment.eraseUnknown,
          'managed_entries_zero': setupOwner == null
              ? false
              : (setupRuntime as NativeOfflineWorkspaceRuntime)
                    .hasNoManagedTotpEntries(setupOwner),
          'same_root': identityHashCode(setupBoot) == setupBeforeId,
          'journal_read': journalRead,
          'journal_phase': setupJournal?.phase.name,
          'enrollment_message': setupEnrollment.message,
        };
        // ignore: avoid_print
        print('SETUP_TERMINAL ${jsonEncode(terminal)}');
        expect(outcome, expected);
        await appEvidence(t, 'empty-setup-outcome');
        final overlay = find.widgetWithText(TextButton, 'Close');
        await t.tap(overlay.hitTestable());
        await until(
          t,
          () async => usable(true) ? true : null,
          'usable On switch after setup',
        );
        await appEvidence(t, 'empty-setup-on');
        final devices = find.byKey(const Key('devices-section'));
        await visible(t, devices);
        final current = find.descendant(
          of: devices,
          matching: find.textContaining('This device'),
        );
        await visible(t, current);
        await t.ensureVisible(current);
        expect(
          find.descendant(of: devices, matching: find.text('Works offline')),
          findsNothing,
        );
        await appEvidence(t, 'empty-setup-current-device');
        await phaseComplete();
      } catch (_) {
        await appEvidence(t, 'empty-setup-failure');
        rethrow;
      }
      return;
    }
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
        () async =>
            t.widget<SwitchListTile>(toggle).onChanged != null ? true : null,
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
      // The reported state, test-only observation: with real codes on this
      // device, a visible "Works offline" must not sit next to a disabled
      // switch on the same screen.
      final closeDialog = find.widgetWithText(TextButton, 'Close');
      if (closeDialog.evaluate().isNotEmpty) {
        await t.tap(closeDialog.hitTestable());
      }
      final offlineClaim = find.descendant(
        of: find.byKey(const Key('devices-section')),
        matching: find.text('Works offline'),
      );
      final claimEnd = DateTime.now().add(const Duration(seconds: 20));
      while (offlineClaim.evaluate().isEmpty &&
          DateTime.now().isBefore(claimEnd)) {
        await t.pump(const Duration(milliseconds: 100));
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 180)),
        );
      }
      final claimVisible = offlineClaim.evaluate().isNotEmpty;
      bool interactive() {
        if (toggle.evaluate().length != 1) return false;
        final tile = t.widget(toggle);
        return tile is SwitchListTile && tile.onChanged != null;
      }

      final usableNow = interactive();
      print(
        'CODES_SCREEN ${jsonEncode({'works_offline_visible': claimVisible, 'switch_usable': usableNow, 'authority_delayed': holdBindingMs > 0})}',
      );
      await appEvidence(t, 'codes-setup-same-screen');
      if (holdBindingMs > 0) {
        // A delayed but legitimate reply: the switch must stay unavailable
        // while authority is missing, then become usable when the reply lands,
        // on this same screen. The below-fold badge is recorded when it is
        // built, and its absence never blocks the switch observation.
        expect(
          usableNow,
          isFalse,
          reason: 'switch unavailable while the legitimate reply is delayed',
        );
        await appEvidence(t, 'codes-setup-authority-delayed');
        var badgeSeen = claimVisible;
        final recovered = await until(
          t,
          () async {
            if (offlineClaim.evaluate().isNotEmpty) badgeSeen = true;
            return interactive() ? true : null;
          },
          'switch interactive after the delayed authority arrives',
          timeout: const Duration(seconds: 90),
        );
        print(
          'CODES_RECOVERY ${jsonEncode({'recovered': recovered, 'badge_seen': badgeSeen})}',
        );
        await appEvidence(t, 'codes-setup-recovered');
      } else if (claimVisible) {
        expect(
          usableNow,
          isTrue,
          reason: 'switch usable while Works offline is visible',
        );
      }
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
      final back = find.byTooltip('Back to settings');
      await visible(t, back);
      await t.tap(back);
      final signOut = find.byKey(const Key('browser-sign-out'));
      await visible(t, signOut);
      await t.ensureVisible(signOut);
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
      expect(await const AndroidProtectedLogoutJournalCell().read(), isNull);
      expect(await store.readDeviceId(), isNull);
      expect(await admission.discover(), isNull);
      expect(await seed.enrollmentJournal(owner), isNull);
      expect((await custody.readCatalog(owner)).entries, isEmpty);
      expectOldWorkspaceFilesAbsent(old.path);
      await phaseComplete();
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
          () async => t.widget<SwitchListTile>(toggle).value ? true : null,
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
