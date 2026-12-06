// Visual verification harness for the drawn notice close X (#387).
// Built with: flutter build web --release -t tool/visual_notice_harness.dart
// Renders the REAL OtpNotice widget from lib/otp_notice.dart under the REAL
// app theme (buildOtpandaTheme from lib/app_theme.dart, Figtree bundled).
import 'package:material_ui/material_ui.dart';
import 'package:otpanda_client/app_theme.dart';
import 'package:otpanda_client/otp_notice.dart';

const commit = String.fromEnvironment('HARNESS_COMMIT', defaultValue: 'local');

void main() {
  runApp(const HarnessApp());
}

class HarnessApp extends StatelessWidget {
  const HarnessApp({super.key});

  @override
  Widget build(BuildContext context) {
    const notices = [
      OtpNotice(
        severity: OtpNoticeSeverity.error,
        message: 'Short error.',
      ),
      OtpNotice(
        severity: OtpNoticeSeverity.error,
        message:
            'Could not complete that request because the server reported a problem while reading your account data. This can happen when the connection drops midway through a sync, when the session has just been renewed on another device, or when the server itself is briefly unavailable. Check your connection, then try again in a few minutes. If it keeps failing, sign out and back in.',
      ),
      OtpNotice(
        severity: OtpNoticeSeverity.warning,
        message:
            'This code expires soon, and the account it belongs to is shared with two other people who may be reading it right now. Anyone with access can see every code for this account, including codes generated after you revoke their access is not possible wording filler to make this card four lines tall.',
      ),
      OtpNotice(
        severity: OtpNoticeSeverity.info,
        message:
            'New sign-in from Chrome on Linux. If this was not you, change your password and review your sessions. You can also revoke the device from Settings, which signs it out everywhere and removes its access to shared accounts immediately and permanently for good measure.',
      ),
    ];
    Widget column(ThemeData theme) => Theme(
      data: theme,
      child: Container(
        color: theme.scaffoldBackgroundColor,
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final n in notices)
              Padding(padding: const EdgeInsets.only(bottom: 10), child: n),
          ],
        ),
      ),
    );
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildOtpandaTheme(Brightness.light),
      darkTheme: buildOtpandaTheme(Brightness.dark),
      home: Scaffold(
        body: SingleChildScrollView(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.all(12),
                child: Text(
                  'OtpNotice harness - Flutter web build of lib/otp_notice.dart @ $commit',
                ),
              ),
              column(buildOtpandaTheme(Brightness.light)),
              column(buildOtpandaTheme(Brightness.dark)),
            ],
          ),
        ),
      ),
    );
  }
}
