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
}) {
  if (width <= 0 || height <= 0 || rowStride < width) return null;
  if (y.length < rowStride * (height - 1) + width) return null;
  try {
    for (final factor in scales) {
      final w = width ~/ factor, h = height ~/ factor;
      if (w < 21 || h < 21) break;
      final argb = _toArgb(y, rowStride, width, w, h, factor);
      final text = _decodeArgb(argb, w, h);
      if (text != null) return text;
    }
    return null;
  } on ArgumentError {
    return null;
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
