import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:ui_web' as ui_web;

import 'package:material_ui/material_ui.dart';
import 'package:web/web.dart' as web;

import 'qr_camera_problem.dart';

const _scriptUrl = 'assets/assets/zxing/zxing-library-0.23.0.min.js';
Future<void>? _loading;

/// Loads the bundled ZXing-js once. The relative URL resolves against the
/// app's base href; there is no CDN fallback.
Future<void> _loadZxing() => _loading ??= () {
  if (globalContext.has('ZXing')) return Future<void>.value();
  final done = Completer<void>();
  final s = web.HTMLScriptElement()..src = _scriptUrl;
  s.onload = ((web.Event _) => done.complete()).toJS;
  s.onerror = ((web.Event _) => done.completeError('zxing')).toJS;
  web.document.head!.append(s);
  return done.future;
}();

int _nextId = 0;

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
      await _loadZxing();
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
        (_) => _scan(),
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
  // size) and makes at most two decode attempts: the plain Hybrid binarizer,
  // then one fallback that rotates between the global-histogram binarizer,
  // inverted colours and Hybrid with TRY_HARDER. Together the ticks cover every
  // size/method pair within nine ticks without more than two decodes per tick.
  static const _factors = [1, 2, 3];
  int _tick = 0;
  // Shown under the preview so a silent scanner can be told from a dead camera.
  int _frames = 0, _attempts = 0, _found = 0;
  String _frameInfo = 'no frames yet';

  String? _decodeAt(int factor, int w, int h, int fallback) {
    final cw = w ~/ factor, ch = h ~/ factor;
    if (cw < 21 || ch < 21) return null;
    _canvas
      ..width = cw
      ..height = ch;
    final ctx = _canvas.getContext('2d') as web.CanvasRenderingContext2D;
    ctx.imageSmoothingEnabled = true;
    ctx.imageSmoothingQuality = 'high';
    ctx.drawImage(_video, 0, 0, cw.toDouble(), ch.toDouble());
    final zx = globalContext['ZXing'] as JSObject;
    JSObject make(String name, JSObject arg) =>
        (zx[name] as JSFunction).callAsConstructor<JSObject>(arg);
    final source = make('HTMLCanvasElementLuminanceSource', _canvas);
    JSObject tryHarder() {
      final hints = (globalContext['Map'] as JSFunction)
          .callAsConstructor<JSObject>();
      hints.callMethod<JSAny?>(
        'set'.toJS,
        (zx['DecodeHintType'] as JSObject)['TRY_HARDER'],
        true.toJS,
      );
      return hints;
    }

    final attempts = <(JSObject Function(), JSObject?)>[
      (() => make('HybridBinarizer', source), null),
      switch (fallback) {
        0 => (() => make('GlobalHistogramBinarizer', source), null),
        1 => (
          () =>
              make('HybridBinarizer', make('InvertedLuminanceSource', source)),
          null,
        ),
        _ => (() => make('HybridBinarizer', source), tryHarder()),
      },
    ];
    for (final (binarizer, hints) in attempts) {
      _attempts++;
      try {
        final bitmap = make('BinaryBitmap', binarizer());
        final reader = (zx['QRCodeReader'] as JSFunction)
            .callAsConstructor<JSObject>();
        final result = hints == null
            ? reader.callMethod<JSObject>('decode'.toJS, bitmap)
            : reader.callMethod<JSObject>('decode'.toJS, bitmap, hints);
        return result.callMethod<JSString>('getText'.toJS).toDart;
      } catch (_) {
        // No code with this method (ZXing throws NotFoundException).
      }
    }
    return null;
  }

  void _scan() {
    final w = _video.videoWidth, h = _video.videoHeight;
    if (w == 0 || h == 0 || _disposed) return;
    _frames++;
    _frameInfo = '${w}x$h';
    final factor = _factors[_tick % _factors.length];
    final fallback = (_tick ~/ _factors.length) % 3;
    _tick++;
    String? text;
    try {
      text = _decodeAt(factor, w, h, fallback);
    } catch (_) {
      text = null;
    }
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
