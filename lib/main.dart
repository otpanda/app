import 'account_security/modal_draft.dart';
import 'adaptive_panel.dart';
import 'offline_totp/code_format.dart';
import 'otp_notice.dart';
import 'pull_to_refresh.dart';
import 'page_reload_stub.dart'
    if (dart.library.js_interop) 'page_reload_web.dart'
    as platform;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/foundation.dart'
    show LicenseRegistry, LicenseEntryWithLineBreaks;
import 'package:flutter/services.dart';

import 'app_theme.dart';
import 'client_second_factor_pending.dart';
import 'demo_workspace_presentation.dart';
import 'theme_controller.dart';
import 'models.dart';
import 'app_navigation_stub.dart'
    if (dart.library.js_interop) 'app_navigation_web.dart';
import 'branding.dart';
import 'service_logo.dart';
import 'source_preview.dart';
import 'access_preview.dart';
import 'browser_account_page.dart';
import 'browser_session_contract.dart';
import 'browser_route_presentation.dart';
import 'fictional_totp_dialog.dart';
import 'native/native_root_stub.dart'
    if (dart.library.io) 'native/native_root_io.dart';
import 'public_service_catalog.dart';

const ink = Color(0xff12281f), green = Color(0xff0a7955);
const line = Color(0xffe0e8e3), pale = Color(0xffe9f8f0);
const muted = Color(0xff5d746a), surface = Color(0xfff4f7f5);

/// Stable, readable avatar colours so each service keeps one look.
Color avatarTint(String name) {
  const tints = [
    Color(0xffdff3e8),
    Color(0xffe3ecfb),
    Color(0xfffbe9dc),
    Color(0xffefe5fa),
    Color(0xfffaf0d2),
    Color(0xffdcf1f3),
  ];
  var h = 0;
  for (final c in name.codeUnits) {
    h = (h * 31 + c) & 0x7fffffff;
  }
  return tints[h % tints.length];
}

// Web hosts the real account flow. Other platforms have no native sign-in yet
// and show an honest page that opens the web app in the system browser.
void registerBundledLicenses() {
  LicenseRegistry.addLicense(() async* {
    for (final (name, path) in const [
      ('Figtree', 'assets/fonts/Figtree-OFL.txt'),
      ('Bricolage Grotesque', 'assets/fonts/BricolageGrotesque-OFL.txt'),
      ('Google Sans', 'assets/fonts/GoogleSans-OFL.txt'),
      ('2FA Directory (service names)', 'assets/2fa-directory-LICENSE.txt'),
      ('flutter_zxing', 'assets/licenses/flutter_zxing-LICENSE.txt'),
      ('zxing-cpp', 'assets/licenses/zxing-cpp-LICENSE.txt'),
      (
        'Font Awesome Free brand icons (CC BY 4.0)',
        'assets/brand-icons/FontAwesome-Free-LICENSE.txt',
      ),
    ]) {
      yield LicenseEntryWithLineBreaks([
        name,
      ], await rootBundle.loadString(path));
    }
  });
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  registerBundledLicenses();
  // Waits at most two seconds for the saved choice, then starts on System.
  await appThemeController.loadBounded();
  runApp(kIsWeb ? const OTPandaApp() : buildNativeRoot());
}

/// Light theme, kept for hosts and tests that name it directly.
ThemeData otpandaTheme() => buildOtpandaTheme(Brightness.light);
ThemeData otpandaDarkTheme() => buildOtpandaTheme(Brightness.dark);

class OTPandaApp extends StatelessWidget {
  const OTPandaApp({super.key, this.themeController});
  final ThemeController? themeController;
  @override
  Widget build(BuildContext context) => ThemeScope(
    controller: themeController ?? appThemeController,
    builder: (context, light, dark, mode) => MaterialApp(
      title: 'OTPanda',
      debugShowCheckedModeBanner: false,
      theme: light,
      darkTheme: dark,
      themeMode: mode,
      // The host owns browser history. Flutter must not overwrite #/ URLs.
      builder: (context, child) => AdaptivePanelScope(
        child: PullReloadHost(
          onReload: platform.pageReload,
          child: Navigator(
            reportsRouteUpdateToEngine: false,
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => const AccountEntryRouter(),
            ),
          ),
        ),
      ),
    ),
  );
}

/// Resume only the bounded account flow after a first-party API callback.
/// The fictional workspace remains separate from authenticated account data.
class AccountEntryRouter extends StatefulWidget {
  final BrowserSessionBridge? bridge;
  const AccountEntryRouter({super.key, this.bridge});
  @override
  State<AccountEntryRouter> createState() => _AccountEntryRouterState();
}

class _AccountEntryRouterState extends State<AccountEntryRouter>
    with WidgetsBindingObserver {
  late final AppNavigation navigation;
  final _providers = ProviderContainer();
  late final ProviderSubscription<String> _route;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    navigation = AppNavigation();
    // The URL sits outside Flutter's navigator. Subscribe to the projection
    // without replacing the provider scopes used by the mounted pages.
    _route = _providers.listen(browserRoutePresentation(navigation), (_, _) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _route.close();
    _providers.dispose();
    navigation.dispose();
    super.dispose();
  }

  @override
  Future<bool> didPopRoute() => Navigator.of(context).maybePop();

  @override
  Widget build(BuildContext context) {
    final route = _route.read();
    return route == 'demo'
        ? ClientHome(
            fictionalCatalog: true,
            onExit: () => navigation.go('codes'),
          )
        : BrowserAccountPage(
            bridge: widget.bridge,
            pendingSignIns:
                widget.bridge is ClientApprovalBridge &&
                    widget.bridge is RealtimeBridge
                ? ClientSecondFactorPending(
                    approver: widget.bridge as ClientApprovalBridge,
                    realtime: widget.bridge as RealtimeBridge,
                  )
                : null,
            navigation: route,
            onNavigate: navigation.go,
            loginEnabled: true,
            accountOnly: true,
            workspaceEnabled: true,
            assignmentEnabled: kIsWeb,
            entryEditEnabled: kIsWeb,
          );
  }
}

class ClientHome extends StatefulWidget {
  // Opt-in only for the local fixture catalog, never inferred from permissions.
  final bool fictionalCatalog;
  final int initialTab;
  // Test/preview fixture: start with no entries or codes, never for real data.
  final bool emptyFixture;
  final VoidCallback? onExit;
  const ClientHome({
    super.key,
    this.fictionalCatalog = false,
    this.initialTab = 0,
    this.emptyFixture = false,
    this.onExit,
  });
  @override
  State<ClientHome> createState() => _ClientHomeState();
}

class _ClientHomeState extends State<ClientHome> {
  final _providers = ProviderContainer();
  late final DemoWorkspaceSeed _seed = (
    initialTab: widget.initialTab,
    empty: widget.emptyFixture,
  );
  DemoWorkspaceView get _demo => _providers.read(demoWorkspace(_seed));
  DemoWorkspace get _actions => _providers.read(demoWorkspace(_seed).notifier);
  List<AccountEntry> get entries => _demo.entries;
  int entrySequence = 0;

  @override
  void dispose() {
    _providers.dispose();
    super.dispose();
  }

  static const names = ['Codes', 'Sources', 'Access', 'Unassigned', 'Entries'];
  static const icons = [
    Icons.password,
    Icons.inbox_outlined,
    Icons.shield_outlined,
    Icons.crop_free,
    Icons.list,
  ];
  void navigate(int value) => _actions.navigate(value);

  Future<void> chooseAccount() async {
    if (!_demo.unassigned) return;
    final choice = await showDialog<String>(
      context: context,
      builder: (_) => _DemoAssignDialog(entries: entries),
    );
    if (choice != null && mounted) _actions.assign(choice);
  }

  Widget dialogTitle(BuildContext context, String title) => Row(
    children: [
      Expanded(child: Text(title)),
      IconButton(
        tooltip: 'Close dialog',
        onPressed: () => Navigator.pop(context),
        icon: const Icon(Icons.close),
      ),
    ],
  );

  Future<void> editEntry([AccountEntry? entry]) async {
    if (entry != null && !entry.manage) return;
    final form = GlobalKey<FormState>();
    final draft = modalDraft((
      service: entry?.service ?? '',
      account: entry?.account ?? '',
      retainedLabel: entry?.service ?? '',
      serviceId: entry?.serviceId,
      websiteHost: entry?.websiteHost,
    ));
    // The service field uses a controller only so the picker can repaint its
    // text without rebuilding that field or its focus and selection.
    final service = TextEditingController(text: entry?.service ?? '');
    final result = await showDialog<AccountEntry>(
      context: context,
      builder: (_) => ProviderScope(
        child: Consumer(
          builder: (context, ref, _) {
            final view = ref.watch(draft);
            ref.listen(draft.select((value) => value.service), (_, value) {
              if (service.text != value) service.text = value;
            });
            return AlertDialog(
              constraints: const BoxConstraints(maxWidth: 400),
              title: dialogTitle(
                context,
                entry == null ? 'Add entry' : 'Edit entry',
              ),
              content: SingleChildScrollView(
                child: Form(
                  key: form,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Fictional preview only. This does not create a real account, connect a source or add an authenticator key.',
                      ),
                      const SizedBox(height: 14),
                      if (entry == null)
                        OutlinedButton.icon(
                          icon: const Icon(Icons.search),
                          label: const Text('Find a service'),
                          onPressed: () async {
                            final selected = await showDialog<PublicService>(
                              context: context,
                              builder: (_) => const PublicServicePicker(),
                            );
                            if (selected != null && context.mounted) {
                              final view = ref.read(draft);
                              ref.read(draft.notifier).update((
                                service: selected.name,
                                account: view.account,
                                retainedLabel: selected.name,
                                serviceId: selected.id,
                                websiteHost: selected.host,
                              ));
                            }
                          },
                        ),
                      TextFormField(
                        controller: service,
                        onChanged: (value) {
                          final view = ref.read(draft);
                          ref.read(draft.notifier).update((
                            service: value,
                            account: view.account,
                            retainedLabel: view.retainedLabel,
                            serviceId: value == view.retainedLabel
                                ? view.serviceId
                                : null,
                            websiteHost: value == view.retainedLabel
                                ? view.websiteHost
                                : null,
                          ));
                        },
                        maxLength: 120,
                        decoration: const InputDecoration(
                          labelText: 'Service or entry label',
                        ),
                        validator: (v) => v == null || v.trim().isEmpty
                            ? 'Enter a service or label.'
                            : null,
                      ),
                      TextFormField(
                        initialValue: view.account,
                        onChanged: (value) {
                          final view = ref.read(draft);
                          ref.read(draft.notifier).update((
                            service: view.service,
                            account: value,
                            retainedLabel: view.retainedLabel,
                            serviceId: view.serviceId,
                            websiteHost: view.websiteHost,
                          ));
                        },
                        maxLength: 120,
                        decoration: const InputDecoration(
                          labelText: 'Username or login (optional)',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () {
                    if (form.currentState!.validate()) {
                      final view = ref.read(draft);
                      Navigator.pop(
                        context,
                        AccountEntry(
                          entry?.id ?? 'demo-${++entrySequence}',
                          view.service.trim(),
                          view.account.trim(),
                          true,
                          serviceId: view.serviceId,
                          websiteHost: view.websiteHost,
                        ),
                      );
                    }
                  },
                  child: Text(entry == null ? 'Create entry' : 'Save changes'),
                ),
              ],
            );
          },
        ),
      ),
    );
    // Dispose after the dialog's closing animation releases its text fields.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    service.dispose();
    if (result != null && mounted) {
      _actions.save(result, replacing: entry != null);
    }
  }

  Future<void> deleteEntry(AccountEntry entry) async {
    if (!entry.manage) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        constraints: const BoxConstraints(maxWidth: 400),
        title: dialogTitle(context, 'Delete entry?'),
        content: Text(
          'Delete ${entry.service} and its fictional saved code? This cannot be undone except by restarting this demo.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete entry'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) _actions.remove(entry.id);
  }

  Widget entryManagement(List<AccountEntry> visible) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Align(
        alignment: Alignment.centerRight,
        child: FilledButton.icon(
          onPressed: () => editEntry(),
          icon: const Icon(Icons.add, size: 18),
          label: const Text('Add entry'),
        ),
      ),
      const SizedBox(height: 12),
      if (visible.isEmpty)
        const Padding(
          padding: EdgeInsets.all(18),
          child: Text('No matching entries.'),
        ),
      ...visible.map(
        (entry) => Padding(
          padding: const EdgeInsets.only(bottom: 11),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  identity(entry),
                  const SizedBox(height: 10),
                  if (entry.manage)
                    Wrap(
                      spacing: 8,
                      children: [
                        OutlinedButton(
                          onPressed: () => editEntry(entry),
                          child: const Text('Edit entry'),
                        ),
                        TextButton(
                          onPressed: () => deleteEntry(entry),
                          child: const Text('Delete entry'),
                        ),
                      ],
                    )
                  else
                    Text(
                      'Shared, read-only. Only the owner can change this entry.',
                      style: TextStyle(fontSize: 12, color: context.pal.muted),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    ],
  );

  Future<void> previewGeneratedCode(AccountEntry entry) async {
    if (!widget.fictionalCatalog) return;
    await showDialog<void>(
      context: context,
      builder: (_) => FictionalTotpDialog(
        entryId: entry.id,
        service: entry.service,
        account: entry.account,
      ),
    );
  }

  Future<void> copy(String entryId, String value) async {
    if (!mounted || _demo.codes[entryId] != value) return;
    await Clipboard.setData(ClipboardData(text: value));
    if (mounted) {
      OtpNotices.of(context).show(
        'Fictional code copied. Other apps may retain clipboard contents.',
        severity: OtpNoticeSeverity.success,
      );
    }
  }

  Widget identity(AccountEntry e) => LayoutBuilder(
    builder: (context, bounds) => Row(
      children: [
        if (bounds.maxWidth >= 80) ...[
          ServiceAvatar(
            service: e.service,
            serviceId: e.serviceId,
            websiteHost: e.websiteHost,
            color: context.pal.avatarFor(e.service),
            ink: context.pal.avatarInk,
            fontSize: 15,
          ),
          const SizedBox(width: 11),
        ],
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                e.service,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                ),
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                e.account,
                style: TextStyle(fontSize: 12, color: context.pal.muted),
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ],
    ),
  );
  Widget card(AccountEntry e, bool compact) {
    final code = _demo.codes[e.id];
    final digits = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          code == null ? '' : spacedCode(code),
          style: TextStyle(
            fontFamily: 'Figtree',
            fontFeatures: const [FontFeature.tabularFigures()],
            fontSize: compact ? 22 : 26,
            fontWeight: FontWeight.w600,
            color: context.pal.ink,
            letterSpacing: compact ? 0.5 : 1.5,
          ),
        ),
        const SizedBox(width: 4),
        IconButton.filledTonal(
          tooltip: 'Copy fictional code',
          onPressed: code == null ? null : () => copy(e.id, code),
          icon: const Icon(Icons.copy_outlined, size: 18),
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
        ),
      ],
    );
    return Card(
      color: context.pal.card,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (compact && code != null)
              Row(
                children: [
                  Expanded(child: identity(e)),
                  const SizedBox(width: 5),
                  digits,
                ],
              )
            else ...[
              identity(e),
              if (code != null)
                Align(alignment: Alignment.centerLeft, child: digits)
              else
                Padding(
                  padding: EdgeInsets.only(top: 12, bottom: 8),
                  child: Text(
                    'No active code',
                    style: TextStyle(color: context.pal.muted, fontSize: 13),
                  ),
                ),
            ],
            Text(
              e.manage
                  ? (code == null ? 'Source not connected' : 'Latest code')
                  : 'Shared · Read-only · Source hidden',
              style: TextStyle(fontSize: 11, color: context.pal.muted),
            ),
            if (widget.fictionalCatalog)
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(0, 32),
                  foregroundColor: context.pal.muted,
                  textStyle: const TextStyle(fontSize: 12),
                ),
                onPressed: () => previewGeneratedCode(e),
                child: const Text('Preview fictional generated code'),
              ),
          ],
        ),
      ),
    );
  }

  Widget grid(
    List<AccountEntry> list,
    double width,
    bool compact, {
    Widget? extra,
  }) {
    final columns = width >= 850
        ? 3
        : width >= 520
        ? 2
        : 1;
    final itemWidth = (width - (columns - 1) * 11) / columns;
    return Wrap(
      spacing: 11,
      runSpacing: 11,
      children:
          list
              .map<Widget>(
                (e) => SizedBox(width: itemWidth, child: card(e, compact)),
              )
              .toList()
            ..addAll([
              if (extra != null) SizedBox(width: itemWidth, child: extra),
            ]),
    );
  }

  Widget unassignedCard({bool spaced = true}) => Container(
    margin: EdgeInsets.only(top: spaced ? 12 : 0),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: context.pal.tip,
      border: Border.all(color: context.pal.tipBorder),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Needs an account match · Only you',
          style: TextStyle(fontSize: 11, color: context.pal.tipInk),
        ),
        const SizedBox(height: 9),
        const Row(
          children: [
            Expanded(
              child: Text(
                'Unassigned code',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            Text(
              '654 321',
              style: TextStyle(
                fontFamily: 'Figtree',
                fontFeatures: [FontFeature.tabularFigures()],
                fontSize: 23,
                letterSpacing: 1,
              ),
            ),
          ],
        ),
        TextButton(
          onPressed: chooseAccount,
          child: const Text('Choose account'),
        ),
      ],
    ),
  );
  Widget content(bool desktop, DemoWorkspaceView view) => LayoutBuilder(
    builder: (context, size) {
      final (
        :tab,
        :query,
        :entries,
        :codes,
        :unassigned,
        :sourceRevoked,
        :tokenRevoked,
      ) = view;
      final visible = entries.where((e) => e.matches(query)).toList();
      final received = visible.where((e) => codes.containsKey(e.id)).toList();
      final rest = visible.where((e) => !codes.containsKey(e.id)).toList();
      final width = size.maxWidth;
      return ListView(
        padding: EdgeInsets.fromLTRB(
          desktop ? 0 : 12,
          20,
          desktop ? 0 : 12,
          30,
        ),
        children: [
          if (!desktop)
            Align(
              alignment: Alignment.centerLeft,
              child: Chip(
                key: ValueKey('sample-chip'),
                label: Text('Temporary demo data'),
                visualDensity: VisualDensity.compact,
                backgroundColor: context.pal.notice,
                side: BorderSide.none,
                labelStyle: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: context.pal.noticeInk,
                ),
              ),
            ),
          Text(
            tab == 0 ? 'Your codes' : names[tab],
            style: TextStyle(
              fontWeight: FontWeight.w700,
              fontFamily: 'BricolageGrotesque',
              fontSize: 28,
              letterSpacing: -0.8,
              color: context.pal.ink,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            [
              'Find the code you came for.',
              'Your private connected sources.',
              'Access to your selected entries.',
              'Private incoming codes awaiting assignment.',
              'All your configured entries.',
            ][tab],
            style: TextStyle(color: context.pal.muted, fontSize: 13),
          ),
          const SizedBox(height: 18),
          if (tab == 0 || tab == 4) ...[
            TextField(
              key: ValueKey(tab),
              decoration: InputDecoration(
                hintText: 'Search services or accounts',
                prefixIcon: Icon(Icons.search, size: 20),
                contentPadding: EdgeInsets.symmetric(vertical: 14),
                filled: true,
                fillColor: context.pal.card,
                isDense: true,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.all(Radius.circular(12)),
                  borderSide: BorderSide(color: context.pal.line),
                ),
              ),
              onChanged: _actions.search,
            ),
            const SizedBox(height: 15),
          ],
          if (tab == 0) ...[
            if (received.isEmpty && !unassigned && rest.isEmpty)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(22),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        query.isEmpty ? 'No codes yet' : 'No matches',
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        query.isEmpty
                            ? 'Add a source and your codes show up here the moment they arrive.'
                            : 'Nothing matches your search.',
                      ),
                      if (query.isEmpty) ...[
                        const SizedBox(height: 14),
                        Wrap(
                          spacing: 10,
                          runSpacing: 8,
                          children: [
                            FilledButton(
                              onPressed: () => navigate(1),
                              child: const Text('Add a source'),
                            ),
                            OutlinedButton(
                              onPressed: () => navigate(4),
                              child: const Text('Add an entry'),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            if (received.isNotEmpty || unassigned)
              Container(
                padding: const EdgeInsets.all(11),
                decoration: BoxDecoration(
                  color: context.pal.pale,
                  border: Border.all(color: context.pal.softBorder),
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.inbox_outlined,
                          size: 17,
                          color: context.pal.accent,
                        ),
                        SizedBox(width: 7),
                        Text(
                          'Received codes',
                          style: TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    LayoutBuilder(
                      builder: (context, inner) => grid(
                        received,
                        inner.maxWidth,
                        !desktop,
                        extra: unassigned
                            ? unassignedCard(spaced: false)
                            : null,
                      ),
                    ),
                  ],
                ),
              ),
            if (rest.isNotEmpty) ...[
              const SizedBox(height: 22),
              const Text(
                'Your entries',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 10),
              grid(rest, width - (desktop ? 0 : 24), !desktop),
            ],
          ] else if (tab == 4)
            entryManagement(visible)
          else if (tab == 3)
            unassigned ? unassignedCard() : const Text('No unassigned codes.')
          else if (tab == 1)
            SourcePreview(
              revoked: sourceRevoked,
              onRevoke: _actions.revokeSource,
            )
          else
            AccessPreview(
              tokenRevoked: tokenRevoked,
              onRevoke: _actions.revokeToken,
            ),
          const SizedBox(height: 24),
          Text(
            'Temporary demo data. Changes here are not saved and reset when you restart.',
            style: TextStyle(fontSize: 12, color: context.pal.muted),
          ),
        ],
      );
    },
  );
  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          _build(context, ref.watch(demoWorkspace(_seed))),
    ),
  );

  Widget _build(BuildContext context, DemoWorkspaceView view) => LayoutBuilder(
    builder: (context, size) {
      final tab = view.tab;
      final desktop = size.maxWidth > 700;
      return Scaffold(
        body: SafeArea(
          child: Column(
            children: [
              Container(
                height: desktop ? 76 : 64,
                decoration: BoxDecoration(
                  color: context.pal.card,
                  border: Border(bottom: BorderSide(color: context.pal.line)),
                ),
                padding: EdgeInsets.symmetric(horizontal: desktop ? 32 : 16),
                child: Row(
                  children: [
                    Image.memory(
                      ottyImage,
                      width: desktop ? 48 : 42,
                      height: desktop ? 48 : 42,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'OTPanda',
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontFamily: 'BricolageGrotesque',
                        fontSize: 23,
                        letterSpacing: -1,
                        color: context.pal.ink,
                      ),
                    ),
                    const Spacer(),
                    if (desktop) ...[
                      Container(
                        key: const ValueKey('sample-chip'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: context.pal.notice,
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(
                          'Temporary demo data',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: context.pal.noticeInk,
                          ),
                        ),
                      ),
                    ],
                    if (desktop) const SizedBox(width: 6),
                    IconButton(
                      tooltip: 'Account & security',
                      onPressed:
                          widget.onExit ??
                          () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (context) => const BrowserAccountPage(
                                loginEnabled: true,
                                accountOnly: true,
                              ),
                            ),
                          ),
                      icon: const Icon(Icons.account_circle_outlined, size: 26),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1260),
                    child: desktop
                        ? Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 24),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                SizedBox(
                                  width: 232,
                                  child: Padding(
                                    padding: const EdgeInsets.only(
                                      top: 22,
                                      right: 18,
                                    ),
                                    child: Column(
                                      children: List.generate(
                                        names.length,
                                        (i) => Padding(
                                          padding: const EdgeInsets.only(
                                            bottom: 8,
                                          ),
                                          child: ListTile(
                                            contentPadding:
                                                const EdgeInsets.symmetric(
                                                  horizontal: 12,
                                                ),
                                            minLeadingWidth: 18,
                                            horizontalTitleGap: 10,
                                            dense: false,
                                            shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(9),
                                            ),
                                            selected: tab == i,
                                            selectedTileColor: context.pal.pale,
                                            selectedColor: context.pal.accent,
                                            leading: Icon(icons[i], size: 18),
                                            title: Text(
                                              names[i],
                                              style: const TextStyle(
                                                fontSize: 14,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                            onTap: () => navigate(i),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(child: content(true, view)),
                              ],
                            ),
                          )
                        : content(false, view),
                  ),
                ),
              ),
            ],
          ),
        ),
        bottomNavigationBar: desktop
            ? null
            : NavigationBar(
                height: 72,
                selectedIndex: tab,
                onDestinationSelected: navigate,
                labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
                destinations: List.generate(
                  names.length,
                  (i) => NavigationDestination(
                    icon: Icon(icons[i], size: 20),
                    label: names[i],
                  ),
                ),
              ),
      );
    },
  );
}

final _demoAssignment = NotifierProvider<_DemoAssignment, String?>(
  _DemoAssignment.new,
);

final class _DemoAssignment extends Notifier<String?> {
  @override
  String? build() => null;
  void select(String? value) => state = value;
}

class _DemoAssignDialog extends StatefulWidget {
  const _DemoAssignDialog({required this.entries});
  final List<AccountEntry> entries;
  @override
  State<_DemoAssignDialog> createState() => _DemoAssignDialogState();
}

class _DemoAssignDialogState extends State<_DemoAssignDialog> {
  final _providers = ProviderContainer();

  @override
  void dispose() {
    _providers.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) {
        final selected = ref.watch(_demoAssignment);
        return AlertDialog(
          constraints: const BoxConstraints(maxWidth: 400),
          title: Row(
            children: [
              const Expanded(child: Text('Assign this code')),
              IconButton(
                tooltip: 'Close dialog',
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Choose an owned entry. Shared recipients could read this code. This assigns only this code, not future messages.',
                ),
                const SizedBox(height: 16),
                DropdownButtonFormField<String>(
                  decoration: const InputDecoration(labelText: 'Owned entry'),
                  initialValue: null,
                  items: widget.entries
                      .where((e) => e.manage)
                      .map(
                        (e) => DropdownMenuItem(
                          value: e.id,
                          child: Text(
                            e.service,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      )
                      .toList(),
                  onChanged: _providers.read(_demoAssignment.notifier).select,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: selected == null
                  ? null
                  : () => Navigator.pop(context, selected),
              child: const Text('Assign code'),
            ),
          ],
        );
      },
    ),
  );
}
