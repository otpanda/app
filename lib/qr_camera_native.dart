import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:material_ui/material_ui.dart';

import 'qr_camera_problem.dart';
import 'qr_decode.dart';
import 'qr_preview_fit.dart';

/// Android/desktop camera preview that decodes QR codes with the pure-Dart
/// decoder. No Google services, no bundled models.
class QrCameraView extends StatefulWidget {
  const QrCameraView({super.key, required this.onText, required this.onError});
  final void Function(String text) onText;
  final void Function(QrCameraProblem problem) onError;
  @override
  State<QrCameraView> createState() => _QrCameraViewState();
}

class _QrCameraViewState extends State<QrCameraView> {
  CameraController? _controller;
  bool _busy = false;
  bool _disposed = false;
  DateTime _last = DateTime.fromMillisecondsSinceEpoch(0);
  // Shown under the preview so a silent scanner can be told from a dead camera.
  int _frames = 0, _tries = 0, _found = 0, _lastMs = 0;
  String _frameInfo = 'no frames yet';
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  Future<void> _start() async {
    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        widget.onError(QrCameraProblem.unavailable);
        return;
      }
      final camera = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );
      final c = CameraController(
        camera,
        ResolutionPreset.veryHigh,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );
      await c.initialize();
      if (_disposed) {
        await c.dispose();
        return;
      }
      _controller = c;
      if (mounted) setState(() {});
      try {
        await c.setFocusMode(FocusMode.auto);
      } catch (_) {
        // Focus control is optional; the camera keeps its default mode.
      }
      await c.startImageStream(_onFrame);
    } on CameraException catch (e) {
      widget.onError(
        e.code.toLowerCase().contains('access')
            ? QrCameraProblem.permissionDenied
            : QrCameraProblem.unavailable,
      );
    } catch (_) {
      widget.onError(QrCameraProblem.unavailable);
    }
  }

  void _onFrame(CameraImage image) {
    final now = DateTime.now();
    if (_busy || now.difference(_last).inMilliseconds < 150) return;
    _busy = true;
    _last = now;
    final plane = image.planes.first;
    _frames++;
    _frameInfo =
        '${image.width}x${image.height} stride ${plane.bytesPerRow} ${image.planes.length} planes';
    final bytes = Uint8List.fromList(plane.bytes);
    final stride = plane.bytesPerRow, w = image.width, h = image.height;
    final started = DateTime.now();
    _tries++;
    Isolate.run(() => decodeQrLuma(bytes, stride, w, h))
        .then<String?>((text) => text, onError: (Object _) => null)
        .then((text) {
          if (_disposed) return;
          _lastMs = DateTime.now().difference(started).inMilliseconds;
          if (text != null) {
            _found++;
            widget.onText(text);
          }
          if (mounted) setState(() {});
        })
        .whenComplete(() => _busy = false);
  }

  @override
  void dispose() {
    _disposed = true;
    _ticker?.cancel();
    final c = _controller;
    if (c != null) {
      if (c.value.isStreamingImages) {
        unawaited(c.stopImageStream().whenComplete(c.dispose));
      } else {
        unawaited(c.dispose());
      }
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = _controller;
    if (c == null || !c.value.isInitialized) {
      return const Center(child: CircularProgressIndicator());
    }
    return QrPreviewFit(
      aspectRatio: displayedPreviewRatio(
        c.value.aspectRatio,
        c.value.previewPauseOrientation ??
            c.value.lockedCaptureOrientation ??
            c.value.deviceOrientation,
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          CameraPreview(c),
          Align(
            alignment: Alignment.bottomCenter,
            child: Container(
              color: const Color(0xAA000000),
              padding: const EdgeInsets.all(4),
              child: Text(
                'Scanner: $_frames frames, $_tries decodes ($_lastMs ms), $_found read. $_frameInfo',
                style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 11),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
