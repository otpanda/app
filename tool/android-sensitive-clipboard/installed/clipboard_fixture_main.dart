// DEBUG-ONLY fixture entry for the installed sensitive-clipboard qualification.
// Drives the REAL app code (copySensitive and the app.otpanda/clipboard channel) over the REAL
// engine into the REAL SensitiveClipboardHost as registered by the REAL MainActivity (extended by
// ClipboardFixtureActivity). Evidence goes to logcat tag CLPFX. SYNTHETIC strings only.
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:otpanda_client/sensitive_clipboard.dart';

const _driver = MethodChannel('clipfx/driver');
const _synthetic = 'synthetic-clipboard-fixture-value-0001';
const _control = 'synthetic-plain-control-value-0001';

Future<void> _log(String name, [Map<String, Object?> kv = const {}]) =>
    _driver.invokeMethod('log', {'name': name, 'kv': kv});

Future<void> _inspect(String label, String expected) =>
    _driver.invokeMethod('inspect', {'label': label, 'expected': expected});

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox());
  await _log('scenario_start', {'scenario': 'clipboard'});
  // The clipboard is readable by the app only while its window has focus.
  var focused = false;
  for (var i = 0; i < 120 && !focused; i++) {
    focused = await _driver.invokeMethod<bool>('hasFocus') ?? false;
    if (!focused) await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  await _log('focus', {'value': focused});

  // 1. Control: a plain copy must NOT read back as sensitive (proves the check discriminates).
  await Clipboard.setData(const ClipboardData(text: _control));
  await _inspect('control_plain', _control);

  // 2. Direct host call: the real host answers true (not the Dart fallback) and flags the clip.
  Object? reply;
  try {
    reply = await sensitiveClipboardChannel.invokeMethod<bool>('copy', {
      'text': _synthetic,
    });
  } catch (e) {
    reply = 'error:${e.runtimeType}';
  }
  await _log('host_reply', {'value': reply});
  await _inspect('host_direct', _synthetic);

  // 3. Missing text argument: host answers error 'args' and leaves the clipboard untouched.
  await Clipboard.setData(const ClipboardData(text: _control));
  String badCode;
  try {
    await sensitiveClipboardChannel.invokeMethod<bool>(
      'copy',
      <String, Object?>{},
    );
    badCode = 'no_error';
  } on PlatformException catch (e) {
    badCode = e.code;
  } catch (e) {
    badCode = 'other:${e.runtimeType}';
  }
  await _log('bad_args_reply', {'code': badCode});
  await _inspect('bad_args_untouched', _control);

  // 4. App entry point used by invite-link and token copy, after a plain copy so stale state
  // cannot pass: a fallback plain copy would read back sensitive=false and fail.
  await Clipboard.setData(const ClipboardData(text: _control));
  await copySensitive(_synthetic);
  await _inspect('copySensitive', _synthetic);
  await _log('done');
}
