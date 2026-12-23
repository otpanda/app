import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../browser_account_page.dart';
import '../client_second_factor_pending.dart';
import '../phone_signin_requester_page.dart';
import 'native_phone_requester.dart';
import 'desktop/desktop_custody.dart';
import 'desktop/desktop_native_auth.dart';
import 'desktop/desktop_platform_impl.dart';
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
        androidRealtimeConnector,
        ioRealtimeConnector;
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
  Future<DesktopPlatform> Function(DesktopOs)? openPlatform,
}) => platform == null
    ? _DesktopPlatformLoader(
        os: os,
        openPlatform: openPlatform ?? CustodyDesktopPlatform.open,
        transport: transport ?? DesktopTransport.live(),
        themeController: themeController,
      )
    : _DesktopBoot(
        platform: platform,
        transport: transport ?? DesktopTransport.live(),
        themeController: themeController,
      );

class _DesktopPlatformLoader extends StatefulWidget {
  const _DesktopPlatformLoader({
    required this.os,
    required this.openPlatform,
    required this.transport,
    this.themeController,
  });
  final DesktopOs os;
  final Future<DesktopPlatform> Function(DesktopOs) openPlatform;
  final DesktopTransport transport;
  final ThemeController? themeController;
  @override
  State<_DesktopPlatformLoader> createState() => _DesktopPlatformLoaderState();
}

final _desktopBoot = FutureProvider.autoDispose
    .family<void, Future<void> Function()>(
      (ref, load) => load(),
      retry: (_, _) => null,
    );

class _DesktopPlatformLoaderState extends State<_DesktopPlatformLoader> {
  final _providers = ProviderContainer();
  late ProviderSubscription<AsyncValue<void>> _boot;
  DesktopPlatform? _platform;
  int _scope = 0;

  @override
  void initState() {
    super.initState();
    _watchPlatform();
  }

  @override
  void didUpdateWidget(_DesktopPlatformLoader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.os != widget.os ||
        !identical(oldWidget.openPlatform, widget.openPlatform)) {
      _boot.close();
      _platform = null;
      _watchPlatform();
    }
  }

  void _watchPlatform() {
    final epoch = ++_scope, os = widget.os, openPlatform = widget.openPlatform;
    _boot = _providers.listen(
      _desktopBoot(() async {
        final opened = await openPlatform(os);
        // The OS adapter and its custody stay outside of provider values.
        if (mounted && epoch == _scope) _platform = opened;
      }),
      (_, _) {
        if (mounted && epoch == _scope) setState(() {});
      },
    );
  }

  @override
  void dispose() {
    ++_scope;
    _boot.close();
    _providers.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ready = _boot.read().hasValue;
    final platform = ready ? _platform : null;
    return platform != null
        ? _DesktopBoot(
            key: ObjectKey(platform),
            platform: platform,
            transport: widget.transport,
            themeController: widget.themeController,
          )
        : const MaterialApp(
            home: Scaffold(body: Center(child: CircularProgressIndicator())),
          );
  }
}

/// The network seams of the root. [live] is the real HTTPS and WebSocket
/// transport; tests inject fakes to drive the whole chain with no network.
class DesktopTransport {
  const DesktopTransport({
    required this.post,
    required this.bearer,
    required this.header,
    this.realtime,
    this.phoneRealtime,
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

  /// Isolated phone rendezvous socket, never the account realtime endpoint.
  final RealtimeConnector? phoneRealtime;
}

class _DesktopBoot extends StatefulWidget {
  const _DesktopBoot({
    super.key,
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

/// Desktop workspace chrome uses only the presence and local generation of
/// the current identity. The bearer session remains in command closures.
typedef _DesktopWorkspaceChrome = ({bool hasSessionIdentity, (int, int) binding});

final _desktopWorkspaceChrome = Provider.autoDispose
    .family<_DesktopWorkspaceChrome, NativeSessionController>(
      (ref, controller) => (
        hasSessionIdentity: controller.session != null,
        // No local lock on desktop yet: its generation is constant.
        binding: (controller.identityEpoch, 0),
      ),
    );

class _DesktopBootState extends State<_DesktopBoot>
    with WidgetsBindingObserver {
  late final NativeSessionController controller;
  late final NativeSessionBridge bridge;
  late final BearerRequest _bearer;
  NativePhoneRequester? phoneRequester;
  final navigationHistory = NativeNavigationHistory();
  final _workspacePresentation = ProviderContainer();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final p = widget.platform;
    final NativeAuth auth = p is DesktopPhoneCustody
        ? DesktopNativeAuth(
            post: widget.transport.post,
            keystore: p.keystore,
            store: p.store,
            apiOrigin: _desktopApiOrigin,
          )
        : NativeAuth(
            post: widget.transport.post,
            keystore: p.keystore,
            browser: p.browser,
            google: const _NoGoogle(),
            store: p.store,
            apiOrigin: _desktopApiOrigin,
            launchUrl: pagesNativeLaunchUrl,
            recognition: p.recognition,
          );
    controller = NativeSessionController(auth);
    if (p is DesktopPhoneCustody) {
      final custody = p as DesktopPhoneCustody;
      phoneRequester = NativePhoneRequester(
        post: widget.transport.post,
        key: custody.phoneKey,
        custody: custody.phoneCustody,
        deviceStore: p.store,
        adopt: custody.adoptPhone,
        clientKind: 'desktop',
        // Display only; do not probe the machine or send a host name.
        platform: () async => {
          'browser': null,
          'os': p.os.describeName,
          'name': null,
        },
      );
    }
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

  void openPhoneSignIn(BuildContext context) {
    final requester = phoneRequester;
    if (requester == null ||
        !{
          NativeSessionPhase.signedOut,
          NativeSessionPhase.signInRequired,
        }.contains(controller.phase)) {
      return;
    }
    final epoch = controller.identityEpoch;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (pageContext) => PhoneSigninRequesterPage(
          start: requester.start,
          restart: requester.restart,
          watch: (changed) => requester.watch(
            connect:
                widget.transport.phoneRealtime ??
                ioRealtimeConnector(
                  Uri.parse('$_desktopApiOrigin/auth/phone-signin/wait')
                      .replace(scheme: 'wss'),
                ),
            changed: changed,
          ),
          claim: () async {
            if (controller.identityEpoch != epoch) {
              throw const NativeAuthException('session_changed');
            }
            try {
              final result = await requester.claim();
              if (controller.identityEpoch != epoch) {
                throw const NativeAuthException('session_changed');
              }
              controller.adoptPhoneSession(result);
            } catch (_) {
              if (controller.identityEpoch != epoch ||
                  controller.phase == NativeSessionPhase.signedIn) {
                rethrow;
              }
              await controller.start();
              if (controller.phase != NativeSessionPhase.signedIn) rethrow;
            }
            if (pageContext.mounted) Navigator.of(pageContext).pop();
          },
        ),
      ),
    );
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
    _workspacePresentation.dispose();
    controller.dispose();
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
    onPhoneSignIn: phoneRequester == null ? null : openPhoneSignIn,
    appWrapper: (widget.platform.authReady || phoneRequester != null)
        ? null
        : (context, child) => _UnavailableFrame(child: child),
    signedInBuilder: (context) => NativeNavigation(
      history: navigationHistory,
      builder: (context, route, navigate) {
        final session = controller.session;
        final epoch = controller.identityEpoch;
        final transferDevice = session?.deviceId;
        final projection = _desktopWorkspaceChrome(controller);
        // NativeApp schedules this route build on controller changes. Sample
        // the same frame so a new view cannot borrow an earlier binding.
        _workspacePresentation.invalidate(projection);
        final chrome = _workspacePresentation.read(projection);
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
            journal: widget.platform.importJournal,
          );
        }
        return BrowserAccountPage(
          bridge: bridge,
          pendingSignIns: !chrome.hasSessionIdentity
              ? null
              : ClientSecondFactorPending(
                  key: ValueKey(chrome.binding),
                  approver: bridge,
                  realtime: bridge,
                ),
          localSecuritySetting: widget.platform is DesktopPhoneCustody
              ? _DesktopProtection(
                  custody: widget.platform as DesktopPhoneCustody,
                )
              : null,
          importSaver: !chrome.hasSessionIdentity ? null : _coordinator,
          transferPageBuilder:
              !chrome.hasSessionIdentity || transferDevice == null
              ? null
              : (existing, refresh) => VerifiedImportFlow(
                  key: ValueKey(chrome.binding),
                  deviceId: transferDevice,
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
                  journal: widget.platform.importJournal,
                  exportPage: NativeExportFlow(
                    deviceId: transferDevice,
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
          sharingIdentity: chrome.binding,
          sharingClient: !chrome.hasSessionIdentity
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

class _DesktopProtection extends StatefulWidget {
  const _DesktopProtection({required this.custody});
  final DesktopPhoneCustody custody;
  @override
  State<_DesktopProtection> createState() => _DesktopProtectionState();
}

final _desktopProtection = FutureProvider.autoDispose
    .family<DesktopKeyProtection, DesktopPhoneCustody>(
      (ref, custody) => custody.protection(),
      retry: (_, _) => null,
    );

class _DesktopProtectionState extends State<_DesktopProtection> {
  final _providers = ProviderContainer();
  late ProviderSubscription<AsyncValue<DesktopKeyProtection>> _protection;

  @override
  void initState() {
    super.initState();
    _watchCustody();
  }

  @override
  void didUpdateWidget(_DesktopProtection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.custody, widget.custody)) {
      _protection.close();
      _watchCustody();
    }
  }

  void _watchCustody() {
    _protection = _providers.listen(_desktopProtection(widget.custody), (_, _) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _protection.close();
    _providers.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = _protection.read().value;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('Sign-in key protection'),
      subtitle: Text(
        p == null
            ? 'Protection level unavailable.'
            : '${switch (p.tier) {
                DesktopProtectionTier.hardware => 'Hardware protected',
                DesktopProtectionTier.osProtected => 'OS protected',
                DesktopProtectionTier.osEncrypted => 'OS-encrypted storage',
              }}. ${p.facility}',
      ),
      leading: const Icon(Icons.key),
    );
  }
}

class _NoGoogle implements GoogleIdTokenSource {
  const _NoGoogle();
  @override
  bool get available => false;
  @override
  Future<String?> idToken({required String nonce}) async => null;
}
