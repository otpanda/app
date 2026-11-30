import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('writer FNF qualification: log only, no verdict assertions on the risk', (tester) async {
    const driver = MethodChannel('org.otpanda.qualify/driver');
    final reply = await driver.invokeMethod<Map<dynamic, dynamic>>('writerFnf');
    for (final c in reply!['cases'] as List) {
      print('WRITER_FNF_CASE=$c');
    }
    print('WRITER_FNF_API=${reply['api']} uid=${reply['uid']}');
    expect(reply['harnessOk'], true);
    print('WRITER_FNF_DONE synthetic disposable noBackup dir only, no keystore, no custody');
  });
}
