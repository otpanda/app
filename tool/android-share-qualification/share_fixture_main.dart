// DEBUG-ONLY fixture entry for the Android share-sheet qualification harness.
// It mounts the REAL SharingPage with its DEFAULT share function (the real
// share_plus call, no override) and a recording transport that returns synthetic
// invite data only: no network, no account, no external recipient. The fixture
// presses the real "Share" button with synthetic pointer events, then waits for
// the harness to close the real Android chooser with BACK. Evidence goes to
// logcat as "SHAREFX ev=log ..." lines. Pass/fail comes only from verify-log.py.
// Run by tool/android-share-qualification/share-qualification.sh.
import 'dart:async';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/main.dart' show otpandaTheme;
import 'package:otpanda_client/management_contract.dart';
import 'package:otpanda_client/session_contract.dart';
import 'package:otpanda_client/sharing_contract.dart';
import 'package:otpanda_client/sharing_page.dart';

const token = 'SHAREFXTOKEN0001';
const expectedLink = 'https://otpanda.github.io/app/#/invite/$token';

void log(String name, [Map<String, Object?> kv = const {}]) {
  final extra = kv.entries.map((e) => ' ${e.key}=${e.value}').join();
  // ignore: avoid_print
  print('SHAREFX ev=log name=$name$extra');
}

final class _Synthetic implements ManagementTransport {
  @override
  Future<SessionResponse> request(
    String path,
    String method,
    Map<String, Object?>? body,
  ) async {
    log('transport', {'path': path});
    final json = switch (path) {
      '/v1/manage/sharing/contacts/list' => '{"contacts":[]}',
      '/v1/manage/sharing/invite/list' => '{"invites":[]}',
      '/v1/manage/sharing/invite/create' =>
        '{"token":"$token","inviteId":"fx1","expiresAt":9}',
      _ => '{"ok":true}',
    };
    return SessionResponse(200, json);
  }
}

Element? _find(bool Function(Element) test) {
  Element? hit;
  void visit(Element e) {
    if (hit != null) return;
    if (test(e)) {
      hit = e;
      return;
    }
    e.visitChildren(visit);
  }

  WidgetsBinding.instance.rootElement?.visitChildren(visit);
  return hit;
}

Element? _byKey(String key) => _find((e) => e.widget.key == Key(key));

bool _hasText(String needle) =>
    _find(
      (e) => switch (e.widget) {
        final Text t => (t.data ?? '').contains(needle),
        _ => false,
      },
    ) !=
    null;

Future<bool> _wait(bool Function() cond, Duration limit) async {
  final end = DateTime.now().add(limit);
  while (DateTime.now().isBefore(end)) {
    if (cond()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  return cond();
}

/// A real pointer down/up at the widget's centre, through the gesture binding.
Future<bool> _tap(String key) async {
  final e = _byKey(key);
  final box = e?.renderObject;
  if (box is! RenderBox || !box.attached) return false;
  final view = PlatformDispatcher.instance.views.first;
  final p = box.localToGlobal(box.size.center(Offset.zero));
  GestureBinding.instance.handlePointerEvent(
    PointerDownEvent(position: p, viewId: view.viewId),
  );
  await Future<void>.delayed(const Duration(milliseconds: 80));
  GestureBinding.instance.handlePointerEvent(
    PointerUpEvent(position: p, viewId: view.viewId),
  );
  return true;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  var copies = 0;
  var resumed = Completer<void>();
  AppLifecycleListener(
    onResume: () {
      if (!resumed.isCompleted) resumed.complete();
    },
  );
  runApp(
    MaterialApp(
      theme: otpandaTheme(),
      home: Scaffold(
        body: SharingPage(
          client: SharingClient(_Synthetic()),
          entries: const [ManagedEntry('e1', 'Fixture', 'fx', true)],
          // Counted, then forwarded to the real clipboard. `share` is NOT
          // overridden: the real _platformShare and share_plus run.
          copy: (s) async {
            copies++;
            log('copy_called', {'n': copies});
            await Clipboard.setData(ClipboardData(text: s));
          },
        ),
      ),
    ),
  );
  log('fixture_start', {'expected_link': expectedLink});
  if (!await _wait(
    () => _byKey('invite-button') != null,
    const Duration(seconds: 30),
  )) {
    log('error', {'what': 'no_invite_button'});
    return;
  }
  await Future<void>.delayed(const Duration(seconds: 2));
  await _tap('invite-button');
  if (!await _wait(
    () => _byKey('terms-confirm') != null,
    const Duration(seconds: 10),
  )) {
    log('error', {'what': 'no_terms_dialog'});
    return;
  }
  await _tap('terms-confirm');
  if (!await _wait(
    () => _byKey('secret-text') != null,
    const Duration(seconds: 10),
  )) {
    log('error', {'what': 'no_invite_dialog'});
    return;
  }
  final shown = (_byKey('secret-text')!.widget as SelectableText).data;
  log('dialog_open', {'link_matches': shown == expectedLink, 'link': shown});

  for (final n in [1, 2]) {
    if (n == 2) {
      while (!File('/data/data/app.otpanda/files/sharefx-next').existsSync()) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    resumed = Completer<void>();
    final ok = await _tap('secret-share');
    log('share_tap', {'n': n, 'tapped': ok});
    // The real chooser takes the foreground; the harness closes it with BACK.
    try {
      await resumed.future.timeout(const Duration(seconds: 120));
    } on TimeoutException {
      log('error', {'what': 'no_resume', 'n': n});
      return;
    }
    log('resumed', {'n': n});
    // The share future may complete a moment after the resume.
    final enabled = await _wait(() {
      final b = _byKey('secret-share')?.widget;
      return b is TextButton && b.onPressed != null;
    }, const Duration(seconds: 15));
    await Future<void>.delayed(const Duration(seconds: 1));
    log('after_share', {
      'n': n,
      'copies': copies,
      'copied_label': _hasText('Copied'),
      'notice':
          _hasText('Sharing could not open') ||
          _hasText('Sharing and copying failed'),
      'share_enabled': enabled,
      'dialog_present': _byKey('secret-text') != null,
      'link_still_shown':
          (_byKey('secret-text')?.widget as SelectableText?)?.data ==
          expectedLink,
    });
  }
  log('done', {'copies': copies});
}
