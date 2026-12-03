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
  // Shown under the preview so a silent scanner can be told from a dead camera.
  int _frames = 0, _tries = 0, _found = 0, _lastMs = 0;
  int _bad = 0, _errors = 0, _lastBytes = 0, _lastRows = 0;
  String _lastError = '';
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
    _lastBytes = bytes.length;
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
          _lastMs = DateTime.now().difference(started).inMilliseconds;
          _lastRows = o.rowsUsed;
          switch (o.status) {
            case QrDecodeStatus.found:
              _found++;
              widget.onText(o.text!);
            case QrDecodeStatus.badBuffer:
              _bad++;
            case QrDecodeStatus.error:
              _errors++;
              _lastError = o.error ?? '';
            case QrDecodeStatus.notFound:
              break;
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
    final strip = Align(
      alignment: Alignment.bottomCenter,
      child: Container(
        width: double.infinity,
        color: const Color(0xAA000000),
        padding: EdgeInsets.fromLTRB(
          8,
          4,
          8,
          4 + MediaQuery.viewPaddingOf(context).bottom,
        ),
        child: Text(
          scannerStripText(
            frames: _frames,
            tries: _tries,
            lastMs: _lastMs,
            found: _found,
            badBuffer: _bad,
            errors: _errors,
            lastError: _lastError,
            frameInfo: _frameInfo,
            bytes: _lastBytes,
            rows: _lastRows,
          ),
          style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 11),
        ),
      ),
    );
    // The strip sits outside the preview fit, which can be wider than the
    // screen, so the text always stays inside the visible area.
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
        strip,
      ],
    );
  }
}

/// Diagnostics line under the preview. Counts rejected buffers and decoder
/// errors separately from frames that were searched and had no code.
String scannerStripText({
  required int frames,
  required int tries,
  required int lastMs,
  required int found,
  required int badBuffer,
  required int errors,
  required String lastError,
  required String frameInfo,
  required int bytes,
  required int rows,
}) =>
    'Scanner: $frames frames, $tries decodes ($lastMs ms), $found read, '
    '$badBuffer bad buffer, $errors errors${lastError.isEmpty ? '' : ' ($lastError)'}. '
    '$frameInfo, $bytes bytes, $rows rows searched';
