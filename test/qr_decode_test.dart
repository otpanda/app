import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:zxing2/qrcode.dart';
import 'package:otpanda_client/qr_camera_native.dart' show scannerStripText;
import 'package:image/image.dart' as img;
import 'package:otpanda_client/otpauth.dart';
import 'package:otpanda_client/qr_decode.dart';

void main() {
  // Fixture: a real QR rendering of a valid otpauth URI, 640x480.
  final png = img.decodePng(
    base64Decode(
      File('test/fixtures/qr-otpauth.png.b64').readAsStringSync().trim(),
    ),
  )!;
  Uint8List luma(int stride) {
    final out = Uint8List(stride * png.height);
    for (var y = 0; y < png.height; y++) {
      for (var x = 0; x < png.width; x++) {
        final p = png.getPixel(x, y);
        out[y * stride + x] = p.luminance.round().clamp(0, 255).toInt();
      }
    }
    return out;
  }

  test('decodes a camera-style Y plane and the result parses', () {
    final text = decodeQrLuma(
      luma(png.width),
      png.width,
      png.width,
      png.height,
    );
    expect(text, startsWith('otpauth://totp/'));
    expect(parseOtpauth(text!).name, 'Example Co');
  });

  test('handles padded rows (stride larger than width)', () {
    final text = decodeQrLuma(
      luma(png.width + 32),
      png.width + 32,
      png.width,
      png.height,
    );
    expect(text, startsWith('otpauth://totp/'));
  });

  test('blank or invalid frames return null', () {
    expect(
      decodeQrLuma(
        Uint8List(640 * 480)..fillRange(0, 640 * 480, 255),
        640,
        640,
        480,
      ),
      isNull,
    );
    expect(decodeQrLuma(Uint8List(10), 640, 640, 480), isNull);
    expect(decodeQrLuma(Uint8List(10), 5, 10, 10), isNull);
  });

  // A 1920x1080 camera-style frame: dark page, black-on-white QR in the middle.
  Uint8List cameraFrame(String text, {int w = 1920, int h = 1080}) {
    final m = Encoder.encode(text, ErrorCorrectionLevel.m).matrix!;
    const mod = 11, quiet = 4;
    final n = m.width, size = (n + 2 * quiet) * mod;
    final out = Uint8List(w * h)..fillRange(0, w * h, 40);
    final ox = (w - size) ~/ 2, oy = (h - size) ~/ 2;
    for (var y = 0; y < size; y++) {
      for (var x = 0; x < size; x++) {
        final mx = x ~/ mod - quiet, my = y ~/ mod - quiet;
        final dark = mx >= 0 && my >= 0 && mx < n && my < n && m.get(mx, my) == 1;
        out[(oy + y) * w + ox + x] = dark ? 10 : 240;
      }
    }
    return out;
  }

  const signin =
      '["otpanda-phone-signin",1,"AbCdEfGhIjKl","otpda_AbCdEfGhIjKlMnOpQrStUvWxYzAbCdEfGhIjKlMnOpQrStUvWxYzAbCdE"]';

  test('a full 1080p dark-page frame with a sign-in QR is read', () {
    final o = decodeQrLumaDetailed(cameraFrame(signin), 1920, 1920, 1080);
    expect(o.status, QrDecodeStatus.found);
    expect(o.text, signin);
  });

  test('the real 1920x1080 frame (2073600 bytes) is decoded on an isolate', () async {
    final frame = cameraFrame(signin);
    expect(frame.length, 2073600);
    // Same call the camera view makes: only plain values cross to the isolate.
    final o = await decodeQrLumaInIsolate(frame, 1920, 1920, 1080);
    expect(o.status, QrDecodeStatus.found);
    expect(o.text, signin);
  });

  test('a buffer shorter than stride x height is searched as far as it goes', () {
    final full = cameraFrame(signin);
    // Missing the bottom 100 rows, below the QR.
    final short = Uint8List.sublistView(full, 0, 1920 * 980);
    final o = decodeQrLumaDetailed(short, 1920, 1920, 1080);
    expect(o.status, QrDecodeStatus.found);
    expect(o.rowsUsed, 980);
    // The plain wrapper keeps returning the text.
    expect(decodeQrLuma(short, 1920, 1920, 1080), signin);
  });

  test('a buffer with too few rows is reported as a bad buffer, quickly', () {
    final o = decodeQrLumaDetailed(Uint8List(1920 * 10), 1920, 1920, 1080);
    expect(o.status, QrDecodeStatus.badBuffer);
    expect(
      decodeQrLumaDetailed(Uint8List(10), 5, 10, 10).status,
      QrDecodeStatus.badBuffer,
    );
  });

  test('a frame with no code is notFound, a decoder failure is an error', () {
    final blank = Uint8List(640 * 480)..fillRange(0, 640 * 480, 40);
    expect(
      decodeQrLumaDetailed(blank, 640, 640, 480).status,
      QrDecodeStatus.notFound,
    );
    // A zero scale divides by zero inside the decoder: reported, not hidden.
    final o = decodeQrLumaDetailed(blank, 640, 640, 480, scales: const [0]);
    expect(o.status, QrDecodeStatus.error);
    expect(o.error, isNotEmpty);
  });

  test('the strip shows rejected buffers and errors separately', () {
    final t = scannerStripText(
      frames: 54,
      tries: 54,
      lastMs: 4,
      found: 0,
      badBuffer: 54,
      errors: 0,
      lastError: '',
      frameInfo: '1920x1080 stride 1920 3 planes',
      bytes: 1000,
      rows: 0,
    );
    expect(t, contains('54 bad buffer'));
    expect(t, contains('0 errors'));
    expect(t, contains('1000 bytes'));
    expect(
      scannerStripText(
        frames: 1, tries: 1, lastMs: 1, found: 0, badBuffer: 0, errors: 2,
        lastError: 'RangeError', frameInfo: 'x', bytes: 1, rows: 1,
      ),
      contains('2 errors (RangeError)'),
    );
  });
}
