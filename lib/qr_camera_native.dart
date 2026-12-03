import 'dart:async';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:material_ui/material_ui.dart';

import 'qr_camera_problem.dart';
import 'qr_decode.dart';
import 'qr_preview_fit.dart';

/// Android/desktop camera preview that decodes QR codes with zxing-cpp
/// (flutter_zxing). No Google services, no bundled models. The decoder runs
/// in its own isolate, so frames are decoded off the UI thread.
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

  @override
  void initState() {
    super.initState();
    unawaited(_start());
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
    final bytes = Uint8List.fromList(plane.bytes);
    final stride = plane.bytesPerRow, w = image.width, h = image.height;
    decodeQrLumaDetailed(bytes, stride, w, h)
        .then<QrDecodeOutcome>(
          (o) => o,
          onError: (Object e) => QrDecodeOutcome(
            QrDecodeStatus.error,
            error: e.runtimeType.toString(),
          ),
        )
        .then((o) {
          if (_disposed) return;
          if (o.status == QrDecodeStatus.found) widget.onText(o.text!);
        })
        .whenComplete(() => _busy = false);
  }

  @override
  void dispose() {
    _disposed = true;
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
    return Stack(
      fit: StackFit.expand,
      children: [
        QrPreviewFit(
          aspectRatio: displayedPreviewRatio(
            c.value.aspectRatio,
            c.value.previewPauseOrientation ??
                c.value.lockedCaptureOrientation ??
                c.value.deviceOrientation,
          ),
          child: CameraPreview(c),
        ),
      ],
    );
  }
}
