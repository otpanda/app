import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/phone_signin_qr.dart';
import 'package:otpanda_client/qr_decode.dart';
import 'package:zxing2/qrcode.dart';

void main() {
  final secret = 'otpda_${List.filled(55, 'A').join()}';
  final text = '["otpanda-phone-signin",1,"abcDEF123456","$secret"]';
  final m = Encoder.encode(text, ErrorCorrectionLevel.l).matrix!;

  Uint8List frame(
    int w,
    int h,
    int qrPx, {
    bool invert = false,
    bool grid = false,
  }) {
    final y = Uint8List(w * h)..fillRange(0, w * h, invert ? 20 : 200);
    final cell = qrPx / (m.width + 8);
    for (var py = 0; py < h; py++) {
      for (var px = 0; px < w; px++) {
        final qx = ((px - 200) / cell).floor() - 4,
            qy = ((py - 60) / cell).floor() - 4;
        final inside =
            px >= 200 &&
            py >= 60 &&
            qx >= -4 &&
            qy >= -4 &&
            qx < m.width + 4 &&
            qy < m.height + 4;
        if (!inside) continue;
        final dark =
            qx >= 0 &&
            qy >= 0 &&
            qx < m.width &&
            qy < m.height &&
            m.get(qx, qy) == 1;
        var v = dark ? 10 : 255;
        if (grid) {
          // Screen subpixel grid: every third column and every other row dims.
          if (px % 3 == 0) v = (v * 0.55).round();
          if (py % 2 == 0) v = (v * 0.8).round();
        }
        y[py * w + px] = invert ? 255 - v : v;
      }
    }
    return y;
  }

  test('sign-in payload parses', () {
    expect(PhoneSigninQr.parse(text), isNotNull);
  });
  test('decodes a sharp full-resolution frame', () {
    final y = frame(1280, 720, 400);
    expect(decodeQrLuma(y, 1280, 1280, 720), text);
  });
  test('decodes a light-on-dark inverted code', () {
    final y = frame(1280, 720, 400, invert: true);
    expect(decodeQrLuma(y, 1280, 1280, 720), text);
  });
  test('decodes a code with a screen pixel grid over it', () {
    final y = frame(1280, 720, 400, grid: true);
    expect(decodeQrLuma(y, 1280, 1280, 720), text);
  });
}
