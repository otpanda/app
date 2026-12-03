import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_zxing/core.dart';
import 'package:otpanda_client/offline_totp/google_migration.dart';
import 'package:otpanda_client/offline_totp/otp_account.dart';
import 'package:otpanda_client/qr_decode.dart';

/// Synthetic accounts only: random secrets, no real data.
List<String> exportUris(int n) {
  final rnd = Random(7);
  final accounts = [
    for (var i = 0; i < n; i++)
      OtpAccount(
        issuer: 'Service number $i',
        accountName: 'person$i@example.test',
        secret: Uint8List.fromList(List.generate(20, (_) => rnd.nextInt(256))),
      ),
  ];
  return encodeMigrationUris(accounts, batchId: 42, perBatch: n);
}

/// A camera-like luma frame: the QR sits on a grey background filling about
/// [fill] of the frame height, optionally blurred and low in contrast.
Future<(Uint8List, int, int, int)> frame(
  String text, {
  int w = 1280,
  int h = 720,
  double fill = 0.8,
  int blur = 0,
  int low = 70,
  int high = 190,
}) async {
  final symbol = await const BarcodeWriter(
    BarcodeFormat.qrCode,
    errorCorrection: ErrorCorrection.low,
  ).encode(text);
  final modules = symbol.width;
  final scale = max(1, (h * fill / (modules + 8)).floor());
  final side = (modules + 8) * scale;
  final y = Uint8List(w * h)..fillRange(0, w * h, 128);
  final ox = (w - side) ~/ 2, oy = (h - side) ~/ 2;
  for (var py = 0; py < side; py++) {
    for (var px = 0; px < side; px++) {
      final mx = px ~/ scale - 4, my = py ~/ scale - 4;
      final dark = mx >= 0 && my >= 0 && mx < modules && my < modules
          ? symbol.isDark(mx, my)
          : false;
      y[(oy + py) * w + ox + px] = dark ? low : high;
    }
  }
  var out = y;
  for (var pass = 0; pass < blur; pass++) {
    final next = Uint8List.fromList(out);
    for (var r = 1; r < h - 1; r++) {
      for (var c = 1; c < w - 1; c++) {
        var s = 0;
        for (var dy = -1; dy <= 1; dy++) {
          for (var dx = -1; dx <= 1; dx++) {
            s += out[(r + dy) * w + c + dx];
          }
        }
        next[r * w + c] = s ~/ 9;
      }
    }
    out = next;
  }
  return (out, w, w, h);
}

void main() {
  for (final n in [1, 3, 10]) {
    test('a Google export QR of $n accounts decodes and parses', () async {
      final uri = exportUris(n).single;
      final (y, stride, w, h) = await frame(uri);
      final text = await decodeQrLuma(y, stride, w, h);
      expect(text, uri);
      expect(parseMigrationUri(text!).accounts, hasLength(n));
    });
    test('and still decodes slightly blurred, $n accounts', () async {
      final uri = exportUris(n).single;
      final (y, stride, w, h) = await frame(uri, blur: 1);
      expect(await decodeQrLuma(y, stride, w, h), uri);
    });
  }
  test('a literal plus in the base64 data still parses', () {
    final uri = exportUris(10).single;
    final plus = uri.replaceAll('%2B', '+');
    expect(plus, contains('+'));
    expect(parseMigrationUri(plus).accounts, hasLength(10));
  });
}
