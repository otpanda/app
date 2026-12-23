import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_zxing/core.dart';
import 'package:material_ui/material_ui.dart';

/// Draws a QR for [text] in black on white with a quiet zone. Local only.
class QrView extends StatefulWidget {
  const QrView(this.text, {super.key, this.size = 280});
  final String text;
  final double size;

  @override
  State<QrView> createState() => _QrViewState();
}

// The opaque token scopes the render-completion signal. The payload and the
// symbol are kept in the mounted renderer, not in provider state or keys.
final _qrPaintReady = FutureProvider.autoDispose.family<void, _QrRenderToken>(
  (ref, token) => token.ready,
  retry: (_, _) => null,
);

class _QrRenderToken {
  _QrRenderToken(this.ready);
  final Future<void> ready;
}

class _QrViewState extends State<QrView> {
  static final _writer = const BarcodeWriter(
    BarcodeFormat.qrCode,
    errorCorrection: ErrorCorrection.low,
  );
  final _providers = ProviderContainer();
  late _QrRenderToken _token;
  _QrPainter? _painter;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _encode();
  }

  @override
  void didUpdateWidget(QrView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) _encode();
  }

  void _encode() {
    _painter = null;
    final generation = ++_generation;
    _token = _QrRenderToken(_encodeLocal(generation, widget.text));
  }

  Future<void> _encodeLocal(int generation, String text) async {
    try {
      final symbol = await _writer.encode(text);
      if (mounted && generation == _generation) _painter = _QrPainter(symbol);
    } catch (_) {
      // Match the existing empty renderer on failure. Do not expose a codec
      // exception containing any of the transfer payload to a provider.
    }
  }

  @override
  void dispose() {
    _painter = null;
    _providers.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) {
        final ready = ref.watch(_qrPaintReady(_token));
        return Semantics(
          label: 'QR code',
          child: CustomPaint(
            size: Size.square(widget.size),
            painter: ready.asData == null ? null : _painter,
          ),
        );
      },
    ),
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
