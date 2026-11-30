import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otpanda_client/qr_preview_fit.dart';

void main() {
  for (final box in [const Size(400, 800), const Size(800, 300)]) {
    testWidgets('preview keeps its proportions and covers $box', (t) async {
      t.view.physicalSize = const Size(1000, 1000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      const ratio = 3 / 4;
      final key = GlobalKey();
      await t.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: SizedBox.fromSize(
              size: box,
              child: QrPreviewFit(
                aspectRatio: ratio,
                child: SizedBox.expand(key: key),
              ),
            ),
          ),
        ),
      );
      final tl = t.getTopLeft(find.byKey(key)),
          br = t.getBottomRight(find.byKey(key));
      final size = Size(br.dx - tl.dx, br.dy - tl.dy);
      expect(size.width / size.height, closeTo(ratio, 0.001));
      expect(size.width, greaterThanOrEqualTo(box.width - 0.01));
      expect(size.height, greaterThanOrEqualTo(box.height - 0.01));
    });
  }

  test('displayed ratio follows CameraPreview: inverse in portrait', () {
    const sensor = 4 / 3; // landscape sensor frame, width over height
    expect(displayedPreviewRatio(sensor, DeviceOrientation.portraitUp), 0.75);
    expect(displayedPreviewRatio(sensor, DeviceOrientation.portraitDown), 0.75);
    expect(
      displayedPreviewRatio(sensor, DeviceOrientation.landscapeLeft),
      sensor,
    );
    expect(
      displayedPreviewRatio(sensor, DeviceOrientation.landscapeRight),
      sensor,
    );
  });
  for (final o in [
    DeviceOrientation.portraitUp,
    DeviceOrientation.landscapeLeft,
  ]) {
    testWidgets('rendered preview ratio matches the sensor frame in $o', (
      t,
    ) async {
      t.view.physicalSize = const Size(1000, 1000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      const sensor = 4 / 3;
      final key = GlobalKey();
      await t.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: SizedBox(
              width: 360,
              height: 720,
              child: QrPreviewFit(
                aspectRatio: displayedPreviewRatio(sensor, o),
                child: SizedBox.expand(key: key),
              ),
            ),
          ),
        ),
      );
      final tl = t.getTopLeft(find.byKey(key)),
          br = t.getBottomRight(find.byKey(key));
      final shown = (br.dx - tl.dx) / (br.dy - tl.dy);
      expect(
        shown,
        closeTo(o == DeviceOrientation.portraitUp ? 0.75 : sensor, 0.001),
      );
    });
  }
}
