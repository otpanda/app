import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../browser_account_page.dart';
import '../sharing_contract.dart';
import '../transfer/owner_bound_import_coordinator.dart';
import '../transfer/native_export_flow.dart';
import '../transfer/verified_import_flow.dart';
import '../sharing_transport.dart';
import '../theme_controller.dart';
import 'android_adapters.dart'
    show
        androidBearerRequest,
        androidHeaderRequest,
        androidJsonPost,
        androidRealtimeConnector;
import 'desktop_platform.dart';
import 'native_app.dart';
import 'native_auth.dart';
import 'native_bridge.dart';
import 'native_handoff.dart';
import 'native_navigation.dart';
import 'native_realtime.dart' show RealtimeConnector;
import 'native_session.dart';

const String _desktopApiOrigin = String.fromEnvironment(
  'OTPANDA_API_ORIGIN',
  defaultValue: 'https://otpanda-api.abrahammurciano.workers.dev',
);

const _webApp = 'https://otpanda.github.io/app/';

/// The shared account and product shell for desktop targets: the same
/// NativeApp sign-in screen, NativeSessionBridge and BrowserAccountPage the
/// Android root uses, composed from a [DesktopPlatform]. It is NOT a browser
/// launcher. Android-only pieces (OS passkey, Google ID token, device enrolment
/// and step-up, local lock, file import picker) are not composed here and are
/// reported as missing seams, not faked.
///
/// The HTTP helpers are platform-neutral dart:io (no cookies, no Origin); they
/// only carry Android in their names.
Widget buildDesktopRoot({
  DesktopPlatform? platform,
  required DesktopOs os,
  DesktopTransport? transport,
  ThemeController? themeController,
}) => _DesktopBoot(
  platform: platform ?? UnsupportedDesktopPlatform(os),
  transport: transport ?? DesktopTransport.live(),
  themeController: themeController,
);

/// The network seams of the root. [live] is the real HTTPS and WebSocket
/// transport; tests inject fakes to drive the whole chain with no network.
class DesktopTransport {
  const DesktopTransport({
    required this.post,
    required this.bearer,
    required this.header,
    this.realtime,
  });
  factory DesktopTransport.live() => DesktopTransport(
    post: androidJsonPost(_desktopApiOrigin),
    bearer: androidBearerRequest(_desktopApiOrigin),
    header: androidHeaderRequest(_desktopApiOrigin),
    realtime: androidRealtimeConnector(_desktopApiOrigin),
  );
  final JsonPost post;
  final BearerRequest bearer;
  final HeaderRequest header;
  final RealtimeConnector? realtime;
}

class _DesktopBoot extends StatefulWidget {
  const _DesktopBoot({
    required this.platform,
    required this.transport,
    this.themeController,
  });
  final DesktopPlatform platform;
  final DesktopTransport transport;
  final ThemeController? themeController;
  @override
  State<_DesktopBoot> createState() => _DesktopBootState();
}

class _DesktopBootState extends State<_DesktopBoot>
    with WidgetsBindingObserver {
  late final NativeSessionController controller;
  late final NativeSessionBridge bridge;
  late final BearerRequest _bearer;
  final navigationHistory = NativeNavigationHistory();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final p = widget.platform;
    controller = NativeSessionController(
      NativeAuth(
        post: widget.transport.post,
        keystore: p.keystore,
        browser: p.browser,
        google: const _NoGoogle(),
        store: p.store,
        apiOrigin: _desktopApiOrigin,
        launchUrl: pagesNativeLaunchUrl,
        recognition: p.recognition,
      ),
    );
    _bearer = widget.transport.bearer;
    bridge = NativeSessionBridge(
      controller,
      _bearer,
      onLogout: () => controller.signOut(),
      googleAvailability: () => false,
      headerRequest: widget.transport.header,
      deviceLabel: p.deviceLabel,
      deviceOs: p.os.describeName,
      settingsEnabled: true,
      realtimeConnector: widget.transport.realtime,
    );
    controller.addListener(_phase);
  }

  OwnerBoundImportCoordinator? _coordinator;
  (int, int)? _coordinatorKey;

  void _phase() {
    switch (controller.phase) {
      case NativeSessionPhase.signedOut:
      case NativeSessionPhase.signInRequired:
        navigationHistory.clear();
      case NativeSessionPhase.signedIn:
      case NativeSessionPhase.unknown:
      case NativeSessionPhase.offline:
        break;
    }
  }

  // Foreground-only realtime, as on Android.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      bridge.realtimeSetForeground(true);
    } else if (state != AppLifecycleState.inactive) {
      bridge.realtimeSetForeground(false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    controller.removeListener(_phase);
    bridge.disposeRealtime();
    navigationHistory.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => NativeApp(
    themeController: widget.themeController,
    controller: controller,
    googleAvailable: false,
    version: const String.fromEnvironment('APP_VERSION'),
    authBridge: bridge,
    appWrapper: widget.platform.authReady
        ? null
        : (context, child) => _UnavailableFrame(child: child),
    signedInBuilder: (context) => NativeNavigation(
      history: navigationHistory,
      builder: (context, route, navigate) {
        final session = controller.session;
        final epoch = controller.identityEpoch;
        Future<bool> current() async =>
            mounted &&
            controller.identityEpoch == epoch &&
            controller.session?.deviceId == session?.deviceId &&
            controller.phase == NativeSessionPhase.signedIn;
        final lockless = (epoch, 0);
        if (session != null && _coordinatorKey != lockless) {
          _coordinatorKey = lockless;
          _coordinator = OwnerBoundImportCoordinator(
            deviceId: session.deviceId,
            current: current,
            readSession: () async {
              final r = await bridge.read('/v1/manage/session');
              return (status: r.status, body: r.body);
            },
            post: bridge.transferPost,
            passkeys: widget.platform.passkeys,
            journal: widget.platform.importJournal,
          );
        }
        return BrowserAccountPage(
          bridge: bridge,
          importSaver: session == null ? null : _coordinator,
          transferPageBuilder: session == null
              ? null
              : (existing, refresh) => VerifiedImportFlow(
                  key: ValueKey(lockless),
                  deviceId: session.deviceId,
                  coordinator: _coordinator,
                  existing: existing,
                  onSaved: refresh,
                  readFile: () async {
                    if (!await current()) return null;
                    final text = await widget.platform.pickImportFile();
                    return await current() ? text : null;
                  },
                  current: current,
                  readSession: () async {
                    final r = await bridge.read('/v1/manage/session');
                    return (status: r.status, body: r.body);
                  },
                  post: bridge.transferPost,
                  passkeys: widget.platform.passkeys,
                  journal: widget.platform.importJournal,
                  exportPage: NativeExportFlow(
                    deviceId: session.deviceId,
                    current: current,
                    readSession: () async {
                      final r = await bridge.read('/v1/manage/session');
                      return (status: r.status, body: r.body);
                    },
                    saveFile: (name, text) async {
                      if (!await current()) return false;
                      return widget.platform.saveExportFile(name, text);
                    },
                    post: bridge.exportPost,
                    passkeys: widget.platform.passkeys,
                  ),
                ),
          // No local lock on desktop yet: generation is constant.
          sharingIdentity: (epoch, 0),
          sharingClient: session == null
              ? null
              : SharingClient(
                  BoundSharingTransport(
                    current: current,
                    send: bridge.sharingPost,
                  ),
                ),
          navigation: route,
          onNavigate: navigate,
          accountOnly: true,
          signOutEnabled: true,
          workspaceEnabled: true,
          entryEditEnabled: true,
          entryDomainsEnabled: true,
        );
      },
    ),
  );

  @override
  String toStringShort() => 'DesktopBoot(redacted)';
}

/// Shown over the shared sign-in screen while the platform cannot sign in: the
/// reason, and the web app as a clearly separate choice.
class _UnavailableFrame extends StatelessWidget {
  const _UnavailableFrame({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => Column(
    children: [
      Expanded(child: child),
      Material(
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Wrap(
              alignment: WrapAlignment.center,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              children: [
                const Text(
                  'Signing in is not available in the desktop app yet.',
                  key: Key('desktop-unavailable'),
                ),
                TextButton(
                  onPressed: () => launchUrl(
                    Uri.parse(_webApp),
                    mode: LaunchMode.externalApplication,
                  ),
                  child: const Text('Open web app'),
                ),
              ],
            ),
          ),
        ),
      ),
    ],
  );
}

class _NoGoogle implements GoogleIdTokenSource {
  const _NoGoogle();
  @override
  bool get available => false;
  @override
  Future<String?> idToken({required String nonce}) async => null;
}
