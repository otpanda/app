import 'dart:typed_data';

import 'package:flutter_zxing/core.dart';

/// The one QR decoder for the whole app, on every platform: zxing-cpp via
/// flutter_zxing, native code on Android/iOS/desktop and WebAssembly on the
/// web. Decoding runs off the UI thread (an isolate natively, a Web Worker
/// on the web), so callers never wrap these calls in their own isolate.
///
/// The previous web decoder (the pure-JS ZXing port) failed to even locate
/// the grid on roughly half of spec-valid dense QR codes, which is what made
/// Google Takeout export codes unreadable from a webcam; zxing-cpp reads
/// them all. See issue #295.
const _reader = BarcodeReader(
  formats: {BarcodeFormat.qrCode},
  options: ReaderOptions(
    tryHarder: true,
    tryRotate: true,
    tryInvert: true,
    tryDownscale: true,
  ),
);

/// Decodes a QR code from a luminance (Y) plane. [rowStride] may be larger
/// than [width] (camera planes are padded). Returns null when no code is
/// found.
///
/// A sharp phone-camera frame of a desktop monitor shows the screen's pixel
/// grid (moire), which can defeat the binarizers at full resolution. So the
/// frame is tried at full size and then box-averaged down by 2 and 3, which
/// removes the grid; the engine's own rotation, inversion and downscale
/// search runs on every size.
Future<String?> decodeQrLuma(
  Uint8List y,
  int rowStride,
  int width,
  int height, {
  List<int> scales = const [1, 2, 3],
}) async =>
    (await decodeQrLumaDetailed(y, rowStride, width, height, scales: scales))
        .text;

/// Why a frame produced no text. Shown on the scanner strip so a silent
/// scanner can be told apart from a camera or decoder problem.
enum QrDecodeStatus { found, notFound, badBuffer, error }

class QrDecodeOutcome {
  const QrDecodeOutcome(
    this.status, {
    this.text,
    this.rowsUsed = 0,
    this.error,
  });
  final QrDecodeStatus status;
  final String? text;

  /// Rows of the frame that were searched (less than the frame height when
  /// the buffer was shorter than stride x height).
  final int rowsUsed;
  final String? error;
}

/// Like [decodeQrLuma] but says why nothing was read. A buffer shorter than
/// stride x height is searched as far as it goes instead of being dropped;
/// anything thrown is reported, never swallowed.
Future<QrDecodeOutcome> decodeQrLumaDetailed(
  Uint8List y,
  int rowStride,
  int width,
  int height, {
  List<int> scales = const [1, 2, 3],
}) async {
  if (width <= 0 || height <= 0 || rowStride < width) {
    return const QrDecodeOutcome(QrDecodeStatus.badBuffer);
  }
  // The last row only needs [width] bytes, not a full stride.
  var rows = height;
  if (y.length < rowStride * (height - 1) + width) {
    rows = y.length < width ? 0 : (y.length - width) ~/ rowStride + 1;
  }
  if (rows < 21) return const QrDecodeOutcome(QrDecodeStatus.badBuffer);
  try {
    for (final factor in scales) {
      final w = width ~/ factor, h = rows ~/ factor;
      if (w < 21 || h < 21) break;
      final buffer = factor == 1
          ? PixelBuffer(y, width: w, height: h, rowStride: rowStride)
          : PixelBuffer(
              _boxAverage(y, rowStride, width, w, h, factor),
              width: w,
              height: h,
            );
      final barcode = await _reader.readPixels(buffer);
      if (barcode != null) {
        return QrDecodeOutcome(
          QrDecodeStatus.found,
          text: barcode.text,
          rowsUsed: rows,
        );
      }
    }
    return QrDecodeOutcome(QrDecodeStatus.notFound, rowsUsed: rows);
  } catch (e) {
    return QrDecodeOutcome(
      QrDecodeStatus.error,
      rowsUsed: rows,
      error: e.runtimeType.toString(),
    );
  }
}

/// Box-averages a padded luminance plane down by [factor] into a compact
/// (stride == width) w x h plane. Averaging before downscaling is what
/// removes the monitor pixel grid from photos of a screen.
Uint8List _boxAverage(
  Uint8List y,
  int rowStride,
  int width,
  int w,
  int h,
  int factor,
) {
  final out = Uint8List(w * h);
  final area = factor * factor;
  for (var row = 0; row < h; row++) {
    for (var x = 0; x < w; x++) {
      var sum = 0;
      for (var dy = 0; dy < factor; dy++) {
        final base = (row * factor + dy) * rowStride + x * factor;
        for (var dx = 0; dx < factor; dx++) {
          sum += y[base + dx];
        }
      }
      out[row * w + x] = sum ~/ area;
    }
  }
  return out;
}
