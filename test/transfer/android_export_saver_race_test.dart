import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/native/foreground_settle.dart';
import 'package:otpanda_client/transfer/android_export_saver.dart';

// The file chooser returns its ticket before Flutter reports `resumed`.
// Synthetic channel (no SAF, no device): proves the Dart ordering handling only.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const ch = MethodChannel('test/export-file');
  final calls = <String>[];
  var fgNow = ForegroundSettle();
  AppLifecycleState? afterChoose;
  Duration? resumeAfter;

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, (c) async {
          calls.add(c.method);
          if (c.method == 'choose') {
            // The chooser stopped the activity; its result is delivered first.
            fgNow.update(afterChoose!);
            final d = resumeAfter;
            if (d != null) {
              Future<void>.delayed(
                d,
                () => fgNow.update(AppLifecycleState.resumed),
              );
            }
            return 'ticket-1';
          }
          if (c.method == 'commit') return true;
          return null;
        });
  });

  Future<bool> run(ForegroundSettle fg, {required bool settle}) {
    final saver = AndroidExportSaver(ch);
    return saver.save('otpanda-aegis.json', '{}', () async {
      if (settle) await fg.settled();
      return fg.resumed;
    });
  }

  test('OLD check: chooser result while not resumed is dropped', () async {
    final fg = fgNow = ForegroundSettle()..update(AppLifecycleState.resumed);
    afterChoose = AppLifecycleState.paused;
    resumeAfter = null;
    expect(await run(fg, settle: false), isFalse);
    expect(calls, ['choose', 'cancel']);
  });

  test('settled check: resumes shortly after, commits exactly once', () async {
    final fg = fgNow = ForegroundSettle()..update(AppLifecycleState.resumed);
    afterChoose = AppLifecycleState.paused;
    resumeAfter = const Duration(milliseconds: 50);
    expect(await run(fg, settle: true), isTrue);
    expect(calls, ['choose', 'commit']);
  });

  test('settled check: never resumes, bounded, cancelled', () async {
    final fg = fgNow = ForegroundSettle(
      timeout: const Duration(milliseconds: 100),
    )..update(AppLifecycleState.resumed);
    afterChoose = AppLifecycleState.hidden;
    resumeAfter = null;
    expect(await run(fg, settle: true), isFalse);
    expect(calls, ['choose', 'cancel']);
  });

  test('operation ended (Back/dispose) while the chooser is open: ticket cancelled, nothing committed', () async {
    final fg = fgNow = ForegroundSettle()..update(AppLifecycleState.resumed);
    afterChoose = AppLifecycleState.resumed;
    resumeAfter = null;
    var live = true;
    final saver = AndroidExportSaver(ch);
    // The same composition the root uses: operation liveness AND foreground.
    final ok = await saver
        .save('otpanda-aegis.json', '{}', () async {
          await fg.settled();
          return live && fg.resumed && live;
        })
        .then((v) => v);
    expect(ok, isTrue); // control: live throughout commits once
    expect(calls, ['choose', 'commit']);
    calls.clear();
    final saver2 = AndroidExportSaver(ch);
    var n = 0;
    final ok2 = await saver2.save('otpanda-aegis.json', '{}', () async {
      await fg.settled();
      // first check (before chooser) live; ended before the post-chooser check
      return n++ == 0;
    });
    expect(ok2, isFalse);
    expect(calls, ['choose', 'cancel']);
  });
}
