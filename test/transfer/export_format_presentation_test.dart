import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/otp_notice.dart';
import 'package:otpanda_client/transfer/export_format_presentation.dart';

void main() {
  test('only one queued format is admitted and notices update atomically', () {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final m = c.read(exportFormatPresentation.notifier);
    ExportFormatView read() => c.read(exportFormatPresentation);
    expect(m.begin('first'), isTrue);
    expect(m.begin('second'), isFalse);
    m.notice((text: 'Result', severity: OtpNoticeSeverity.success));
    m.finish();
    expect(read().pendingFormat, isNull);
    expect(read().notice, (
      text: 'Result',
      severity: OtpNoticeSeverity.success,
    ));
    expect(m.begin('second'), isTrue);
    expect(read().notice, isNull);
  });

  test('queued navigation stays in bounds and cannot move a later display', () {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final m = c.read(exportFormatPresentation.notifier);
    ExportFormatView read() => c.read(exportFormatPresentation);
    void show(Object token, int count) => m.showQr(
      token: token,
      count: count,
      unavailable: 0,
      displayNameNote: false,
      notes: const [],
    );
    final first = Object();
    expect(m.begin('qr'), isTrue);
    show(first, 2);
    m.finish();
    expect(m.begin('other'), isFalse);
    m.move(first, 1);
    m.move(first, 1);
    expect(read().qr?.index, 1);
    m.drop(null);
    expect(read().qr, isNull);
    expect(m.begin('qr'), isTrue);
    final second = Object();
    show(second, 2);
    m.finish();
    m.move(first, 1);
    m.move(second, -1);
    expect(read().qr?.index, 0);
    m.move(second, 1);
    expect(read().qr?.index, 1);
  });
}
