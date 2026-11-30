import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// The ratio CameraPreview itself lays out with (camera 0.12.2): the sensor
/// ratio in landscape, its inverse otherwise. The box handed to
/// [QrPreviewFit] must use this, not the raw sensor ratio, or a portrait
/// preview is distorted.
double displayedPreviewRatio(
  double sensorRatio,
  DeviceOrientation orientation,
) =>
    orientation == DeviceOrientation.landscapeLeft ||
        orientation == DeviceOrientation.landscapeRight
    ? sensorRatio
    : 1 / sensorRatio;

/// Fills the available space with a camera preview without changing its
/// proportions: the preview is scaled to cover the box and the overflow is
/// cropped. A preview placed in tight constraints on its own is stretched.
class QrPreviewFit extends StatelessWidget {
  const QrPreviewFit({
    super.key,
    required this.aspectRatio,
    required this.child,
  });

  /// Width divided by height of the preview as the user sees it.
  final double aspectRatio;
  final Widget child;

  @override
  Widget build(BuildContext context) => ClipRect(
    child: SizedBox.expand(
      child: FittedBox(
        fit: BoxFit.cover,
        child: SizedBox(width: aspectRatio * 1000, height: 1000, child: child),
      ),
    ),
  );
}
