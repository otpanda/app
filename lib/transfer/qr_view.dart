import 'package:flutter_zxing/core.dart';
import 'package:material_ui/material_ui.dart';

/// Draws a QR for [text] in black on white with a quiet zone. Local only.
class QrView extends StatelessWidget {
  const QrView(this.text, {super.key, this.size = 280});
  final String text;
  final double size;

  static final _writer = const BarcodeWriter(
    BarcodeFormat.qrCode,
    errorCorrection: ErrorCorrection.low,
  );

  @override
  Widget build(BuildContext context) => FutureBuilder<BarcodeSymbol>(
    future: _writer.encode(text),
    builder: (context, snapshot) {
      final symbol = snapshot.data;
      return Semantics(
        label: 'QR code',
        child: CustomPaint(
          size: Size.square(size),
          painter: symbol == null ? null : _QrPainter(symbol),
        ),
      );
    },
  );
}

class _QrPainter extends CustomPainter {
  _QrPainter(this.symbol);
  final BarcodeSymbol symbol;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = Colors.white);
    const quiet = 4;
    final cell = size.width / (symbol.width + quiet * 2);
    final p = Paint()..color = Colors.black;
    for (var y = 0; y < symbol.height; y++) {
      for (var x = 0; x < symbol.width; x++) {
        if (symbol.isDark(x, y)) {
          canvas.drawRect(
            Rect.fromLTWH(
              (x + quiet) * cell,
              (y + quiet) * cell,
              cell + 0.5,
              cell + 0.5,
            ),
            p,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter old) => old.symbol != symbol;
}
