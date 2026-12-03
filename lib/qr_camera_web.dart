import 'dart:async';
import 'dart:js_interop';
import 'dart:ui_web' as ui_web;

import 'package:flutter_zxing/core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:web/web.dart' as web;

import 'qr_camera_problem.dart';

/// Web camera preview that decodes QR codes with the same zxing-cpp engine
/// as every other platform, compiled to WebAssembly and run in a Web Worker
/// by flutter_zxing. It replaced the bundled ZXing-js, which failed to locate
/// the grid on about half of spec-valid dense QR codes (issue #295).
const _reader = BarcodeReader(
  formats: {BarcodeFormat.qrCode},
  options: ReaderOptions(
    tryHarder: true,
    tryRotate: true,
    tryInvert: true,
    tryDownscale: true,
  ),
);

class QrCameraView extends StatefulWidget {
  const QrCameraView({super.key, required this.onText, required this.onError});
  final void Function(String text) onText;
  final void Function(QrCameraProblem problem) onError;
  @override
  State<QrCameraView> createState() => _QrCameraViewState();
}

class _QrCameraViewState extends State<QrCameraView> {
  late final String _viewType = 'otpanda-qr-video-${_nextId++}';
  final web.HTMLVideoElement _video = web.HTMLVideoElement();
  final web.HTMLCanvasElement _canvas = web.HTMLCanvasElement();
  web.MediaStream? _stream;
  Timer? _timer;
  bool _disposed = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _video
      ..autoplay = true
      ..muted = true
      ..setAttribute('playsinline', 'true')
      ..style.width = '100%'
      ..style.height = '100%'
      ..style.objectFit = 'cover';
    ui_web.platformViewRegistry.registerViewFactory(
      _viewType,
      (int _) => _video,
    );
    unawaited(_start());
  }

  Future<void> _start() async {
    try {
      final constraints = web.MediaStreamConstraints(
        video: {
          'facingMode': 'environment',
          'width': {'ideal': 1920},
          'height': {'ideal': 1080},
        }.jsify()!,
        audio: false.toJS,
      );
      final stream = await web.window.navigator.mediaDevices
          .getUserMedia(constraints)
          .toDart;
      if (_disposed) {
        _stop(stream);
        return;
      }
      _stream = stream;
      _video.srcObject = stream;
      _timer = Timer.periodic(
        const Duration(milliseconds: 150),
        (_) => unawaited(_scan()),
      );
    } catch (e) {
      final denied = e.toString().contains('NotAllowedError');
      widget.onError(
        denied ? QrCameraProblem.permissionDenied : QrCameraProblem.unavailable,
      );
    }
  }

  // Each tick looks at one frame size (1x, 1/2, 1/3 in turn; a webcam pointed
  // at a screen sees the pixel grid, which can defeat the binarizer at full
  // size). The engine itself runs its full rotation/inversion/downscale
  // search on every size.
  static const _factors = [1, 2, 3];
  int _tick = 0;
  // Shown under the preview so a silent scanner can be told from a dead camera.
  int _frames = 0, _attempts = 0, _found = 0;
  String _frameInfo = 'no frames yet';

  Future<String?> _decodeAt(int factor, int w, int h) async {
    final cw = w ~/ factor, ch = h ~/ factor;
    if (cw < 21 || ch < 21) return null;
    _canvas
      ..width = cw
      ..height = ch;
    final ctx = _canvas.getContext('2d') as web.CanvasRenderingContext2D;
    ctx.imageSmoothingEnabled = true;
    ctx.imageSmoothingQuality = 'high';
    ctx.drawImage(_video, 0, 0, cw.toDouble(), ch.toDouble());
    final pixels = ctx.getImageData(0, 0, cw, ch).data.toDart;
    final barcode = await _reader.readPixels(
      PixelBuffer(
        pixels.buffer.asUint8List(pixels.offsetInBytes, pixels.lengthInBytes),
        width: cw,
        height: ch,
        layout: PixelLayout.rgba,
      ),
    );
    return barcode?.text;
  }

  Future<void> _scan() async {
    final w = _video.videoWidth, h = _video.videoHeight;
    if (w == 0 || h == 0 || _disposed || _busy) return;
    _busy = true;
    _frames++;
    _frameInfo = '${w}x$h';
    final factor = _factors[_tick % _factors.length];
    _tick++;
    _attempts++;
    String? text;
    try {
      text = await _decodeAt(factor, w, h);
    } catch (_) {
      text = null;
    }
    _busy = false;
    if (mounted) setState(() {});
    if (text == null) return;
    _found++;
    // Outside the decode try: an error thrown by the page's own handler used
    // to be swallowed here as "no code in this frame", which looks exactly like
    // a scanner that never reacts. Now it reaches the console / error zone.
    try {
      widget.onText(text);
    } catch (_) {
      // The pages show their own visible error; never leak the error (it may
      // be derived from the code) and never let a Timer callback go unhandled.
      web.console.error('QR handler failed'.toJS);
    }
  }

  void _stop(web.MediaStream s) {
    final tracks = s.getTracks().toDart;
    for (final t in tracks) {
      t.stop();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    final s = _stream;
    if (s != null) _stop(s);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      HtmlElementView(viewType: _viewType),
      Align(
        alignment: Alignment.bottomCenter,
        child: Container(
          color: const Color(0xAA000000),
          padding: const EdgeInsets.all(4),
          child: Text(
            'Scanner: $_frames frames, $_attempts decode attempts, codes read: $_found. $_frameInfo',
            style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 11),
          ),
        ),
      ),
    ],
  );
}

int _nextId = 0;
