import 'dart:isolate';
import 'dart:typed_data';

import 'package:zxing2/qrcode.dart';

/// Decodes a QR code from a luminance (Y) plane. [rowStride] may be larger
/// than [width] (camera planes are padded). Returns null when no code is
/// found. Pure Dart, no platform services.
///
/// A sharp phone-camera frame of a desktop monitor shows the screen's pixel
/// grid (moire), which can defeat the binarizers at full resolution. So the
/// frame is tried at full size and then box-averaged down by 2 and 3, which
/// removes the grid; each size is tried with both binarizers, normal and
/// inverted.
String? decodeQrLuma(
  Uint8List y,
  int rowStride,
  int width,
  int height, {
  List<int> scales = const [1, 2, 3],
}) => decodeQrLumaDetailed(y, rowStride, width, height, scales: scales).text;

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
QrDecodeOutcome decodeQrLumaDetailed(
  Uint8List y,
  int rowStride,
  int width,
  int height, {
  List<int> scales = const [1, 2, 3],
}) {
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
      final argb = _toArgb(y, rowStride, width, w, h, factor);
      final text = _decodeArgb(argb, w, h);
      if (text != null) {
        return QrDecodeOutcome(
          QrDecodeStatus.found,
          text: text,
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

Int32List _toArgb(
  Uint8List y,
  int rowStride,
  int width,
  int w,
  int h,
  int factor,
) {
  final argb = Int32List(w * h);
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
      final v = factor == 1 ? sum : sum ~/ area;
      argb[row * w + x] = 0xff000000 | (v << 16) | (v << 8) | v;
    }
  }
  return argb;
}

String? _decodeArgb(Int32List argb, int w, int h) {
  final source = RGBLuminanceSource(w, h, argb);
  final hints = DecodeHints()..put(DecodeHintType.tryHarder);
  // A screen shown to a camera (moire, blur, uneven light) often defeats one
  // thresholding method but not the other, so try both before giving up.
  for (final bitmap in [
    BinaryBitmap(HybridBinarizer(source)),
    BinaryBitmap(GlobalHistogramBinarizer(source)),
    BinaryBitmap(HybridBinarizer(InvertedLuminanceSource(source))),
  ]) {
    try {
      return QRCodeReader().decode(bitmap, hints: hints).text;
    } on ReaderException {
      continue;
    }
  }
  return null;
}

/// Runs [decodeQrLumaDetailed] on another isolate.
///
/// Kept at top level on purpose: a closure made inside a widget's method
/// shares one scope with everything else in that method (the camera image,
/// the widget itself), so spawning it tried to send those unsendable objects
/// and threw ArgumentError on every frame. Here the closure can only see the
/// four plain values it is given.
Future<QrDecodeOutcome> decodeQrLumaInIsolate(
  Uint8List y,
  int rowStride,
  int width,
  int height,
) => Isolate.run(() => decodeQrLumaDetailed(y, rowStride, width, height));
