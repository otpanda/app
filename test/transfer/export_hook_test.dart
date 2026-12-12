import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/transfer/transfer_pages.dart';

void main() {
  Widget app(VoidCallback? onExport) => MaterialApp(
    theme: buildOtpandaTheme(Brightness.light),
    home: Scaffold(
      body: TransferCodesPage(onScanImport: () {}, onExport: onExport),
    ),
  );
  testWidgets('no export hook: no Export card, import unchanged', (t) async {
    await t.pumpWidget(app(null));
    expect(find.text('Export'), findsNothing);
    expect(find.text('Scan QR code'), findsOneWidget);
    expect(find.textContaining('or open a file'), findsNothing);
    expect(find.textContaining('Review accounts before saving.'), findsOneWidget);
  });
  testWidgets('export hook: card with warning, tap opens it', (t) async {
    var opened = 0;
    await t.pumpWidget(app(() => opened++));
    expect(find.textContaining('fresh passkey confirmation'), findsOneWidget);
    expect(find.textContaining('only open them in private'), findsOneWidget);
    await t.tap(find.text('Export'));
    expect(opened, 1);
  });
}
