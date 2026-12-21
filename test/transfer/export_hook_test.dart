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
    expect(find.textContaining('or import a file'), findsNothing);
    expect(find.textContaining('Review before saving.'), findsOneWidget);
  });
  testWidgets('export hook: card with warning, tap opens it', (t) async {
    var opened = 0;
    await t.pumpWidget(app(() => opened++));
    expect(
      find.textContaining('Google Authenticator QR codes or a file.'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Confirm with a passkey each time.'),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        'Anyone with the export can generate your sign-in codes.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('Keep it private.'), findsOneWidget);
    await t.tap(find.text('Export'));
    expect(opened, 1);
  });
}
