// DEBUG-ONLY fixture entry for the contacts qualification emulator harness.
// Drives the REAL ChannelContactEmails over the REAL engine channel
// (app.otpanda/contacts) into the REAL ContactSuggestionsHost as registered by
// the REAL MainActivity (extended by ContactsFixtureActivity). Reports evidence
// through the debug-only "contactsfx/driver" channel to logcat (tag CNTFX).
// Run by tool/android-contacts-qualification/contacts-qualification.sh.
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:otpanda_client/native/native_contacts.dart';

const _driver = MethodChannel('contactsfx/driver');

Future<void> _log(String name, [Map<String, Object?> kv = const {}]) async {
  try {
    await _driver.invokeMethod('log', {'name': name, 'kv': kv});
  } catch (_) {}
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox());
  final cfg = await _driver.invokeMethod<Map<dynamic, dynamic>>('config') ?? {};
  final scenario = cfg['scenario'] as String? ?? 'none';
  final query = cfg['query'] as String? ?? 'dana';
  final recreated = cfg['recreated'] == true;
  const source = ChannelContactEmails();
  await _log('scenario_start', {'scenario': scenario, 'recreated': recreated});

  switch (scenario) {
    case 'seed_granted':
      await _driver.invokeMethod('clear');
      final needed = await source.needsPermission();
      await _log('needs_permission', {'value': needed});
      await _driver.invokeMethod('seed', {
        'contacts': [
          {'name': 'Dana Fixture', 'email': 'dana@example.test'},
          {'name': 'Rami Fixture', 'email': 'rami@example.test'},
        ],
      });
      final r = await source.suggest(query);
      await _log('suggest_result', {
        'count': r.length,
        'emails': r.map((e) => e.email).join(','),
        'names': r.map((e) => (e.name ?? '').replaceAll(' ', '_')).join(','),
      });
      // "Fixture" is in both names and in neither address: proves a name-only
      // match and the name sort (Dana before Rami).
      final byName = await source.suggest('Fixture');
      await _log('name_query_result', {
        'count': byName.length,
        'emails': byName.map((e) => e.email).join(','),
        'names': byName.map((e) => (e.name ?? '').replaceAll(' ', '_')).join(','),
      });
    case 'prompt_allow' || 'prompt_deny':
      // No re-seed here: the harness revokes WRITE_CONTACTS too (holding any CONTACTS-group
      // permission makes the system auto-grant the request with no dialog). The fixture rows
      // persist in the contacts provider from the seed_granted phase; revoking permissions does
      // not remove them. If they were ever absent, the verifier fails closed on the empty result.
      final needed = await source.needsPermission();
      await _log('needs_permission', {'value': needed});
      final r = await source.suggest(query);
      await _log('suggest_result', {
        'count': r.length,
        'emails': r.map((e) => e.email).join(','),
        'names': r.map((e) => (e.name ?? '').replaceAll(' ', '_')).join(','),
      });
    case 'prompt_destroy':
      if (!recreated) {
        // Start a suggest (the system prompt appears), then recreate the activity
        // underneath it. The old engine dies with the activity, so the first
        // future's completion is NOT observable here; the native
        // activity_destroy log is the destroy evidence.
        final f = source.suggest(query);
        f.then((r) => _log('first_result', {'count': r.length}));
        await Future<void>.delayed(const Duration(seconds: 1));
        await _driver.invokeMethod('recreateNow');
      } else {
        // Fresh activity and fresh engine after the mid-prompt recreate, with the
        // permission STILL revoked (the harness grants nothing in this scenario).
        // Observed platform behavior (API 34 google_apis): the pre-recreate
        // permission prompt SURVIVES the destroy and stays answerable, and this
        // early duplicate suggest is cancelled empty at once ("Can request only
        // one set of permissions at a time") - an explicit cancellation, not a
        // wedge. The harness allows the surviving prompt; once the grant takes
        // effect (needsPermission flips false), a fresh query must return the
        // contact. That subsequent query is the not-wedged proof; no claim that
        // the interrupted suggest itself was transparently fulfilled.
        final needed = await source.needsPermission();
        await _log('needs_permission', {'value': needed, 'recreated': true});
        final r = await source.suggest(query);
        await _log('second_result', {
          'count': r.length,
          'emails': r.map((e) => e.email).join(','),
          'names': r.map((e) => (e.name ?? '').replaceAll(' ', '_')).join(','),
        });
        for (var i = 0; i < 60; i++) {
          if (!await source.needsPermission()) break;
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
        final stillNeeded = await source.needsPermission();
        await _log('needs_permission', {
          'value': stillNeeded,
          'phase': 'after_allow',
        });
        final r2 = await source.suggest(query);
        await _log('third_result', {
          'count': r2.length,
          'emails': r2.map((e) => e.email).join(','),
        });
      }
  }
}
