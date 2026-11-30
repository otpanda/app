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
}
