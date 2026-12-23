import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'account_security/listenable_projection.dart';

/// Breakpoint between the full-screen and side-panel presentations, matching
/// the workspace shell's desktop cutoff.
const adaptivePanelBreakpoint = 700.0;

/// Width of the side panel at a given screen width: 42% of it, clamped to a
/// readable range.
double adaptivePanelWidth(double width) => (width * 0.42).clamp(360.0, 520.0);

/// Whether the main content fits unsquished next to a side panel at this
/// screen width: the workspace content column caps at 1100 logical pixels
/// and the divider takes 1 more.
bool adaptivePanelDocked(double width) =>
    width - adaptivePanelWidth(width) - 1 >= 1100;

/// How a side panel presents at a screen width.
enum AdaptivePanelMode {
  /// Mobile sized screens: the panel replaces the page.
  fullScreen,

  /// Medium screens, too narrow for an unsquished side-by-side view: the
  /// panel floats over the main content, which is covered by an overlay and
  /// not interactive.
  floating,

  /// Very wide screens: the panel docks next to the main content and both
  /// stay fully interactive.
  docked,
}

AdaptivePanelMode adaptivePanelModeFor(double width) {
  if (width <= adaptivePanelBreakpoint) return AdaptivePanelMode.fullScreen;
  return adaptivePanelDocked(width)
      ? AdaptivePanelMode.docked
      : AdaptivePanelMode.floating;
}

/// Presents a flow as a full-screen view on narrow screens, a floating side
/// panel over a dimmed overlay on medium ones, and a docked side panel on
/// very wide ones (see [AdaptivePanelMode]), so dialogs that outgrow a small
/// centered box get room without two separate layouts. Docking needs an
/// [AdaptivePanelScope] above the calling context (the app root provides
/// one); without it very wide screens fall back to the floating panel.
///
/// The child is usually an [AdaptivePanel], which gives both presentations
/// the same header, scrolling body and action footer. Popping the route
/// (Navigator.pop) closes either presentation with the given result.
Future<T?> showAdaptivePanel<T>({
  required BuildContext context,
  required WidgetBuilder builder,

  /// Tapping outside closes the flow like the dialog it replaces; a flow
  /// that must finish (a save in flight) guards this with PopScope or passes
  /// false here.
  bool barrierDismissible = true,
}) {
  final width = MediaQuery.sizeOf(context).width;
  // Very wide screens dock the flow next to the main content through the
  // nearest panel host, unless this flow is itself inside a side panel (the
  // sharing screen's dialogs float above the window instead).
  final host = AdaptivePanelScope.maybeOf(context, listen: false);
  if (adaptivePanelModeFor(width) == AdaptivePanelMode.docked &&
      host != null &&
      !AdaptivePanelSlot.inside(context)) {
    return host.open<T>(builder, dismissible: barrierDismissible);
  }
  final wide = width > adaptivePanelBreakpoint;
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.black54,
    transitionDuration: const Duration(milliseconds: 200),
    pageBuilder: (context, animation, secondary) {
      final theme = Theme.of(context);
      final content = builder(context);
      if (!wide) {
        return Dialog.fullscreen(
          backgroundColor: theme.scaffoldBackgroundColor,
          child: SafeArea(child: content),
        );
      }
      return Align(
        alignment: Alignment.centerRight,
        child: SizedBox(
          key: const Key('adaptive-side-panel'),
          width: adaptivePanelWidth(MediaQuery.sizeOf(context).width),
          height: double.infinity,
          child: Material(
            elevation: 16,
            color: theme.colorScheme.surface,
            child: SafeArea(child: content),
          ),
        ),
      );
    },
    transitionBuilder: (context, animation, secondary, child) {
      if (!wide) {
        return FadeTransition(opacity: animation, child: child);
      }
      final slide = Tween<Offset>(
        begin: const Offset(1, 0),
        end: Offset.zero,
      ).animate(CurvedAnimation(parent: animation, curve: Curves.easeOutCubic));
      return SlideTransition(position: slide, child: child);
    },
  );
}

/// Shared layout for flows shown through [showAdaptivePanel]: a header with
/// title and close button, a scrolling body capped at a readable width, and a
/// footer with the flow's actions. Identical in both presentations.
class AdaptivePanel extends StatelessWidget {
  final String title;

  /// Body content; scrolls when it does not fit.
  final Widget child;

  /// Footer actions, laid out end-aligned like dialog actions.
  final List<Widget> actions;

  /// Closes the flow, usually Navigator.pop. Null hides the close button
  /// (for example while a save must finish).
  final VoidCallback? onClose;

  const AdaptivePanel({
    super.key,
    required this.title,
    required this.child,
    this.actions = const [],
    this.onClose,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 16, 8, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(title, style: theme.textTheme.headlineSmall),
              ),
              if (onClose != null)
                IconButton(
                  key: const Key('adaptive-panel-close'),
                  tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                  onPressed: onClose,
                  icon: const Icon(Icons.close),
                ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: child,
              ),
            ),
          ),
        ),
        if (actions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
            child: Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              runSpacing: 8,
              children: actions,
            ),
          ),
      ],
    );
  }
}

/// Marks content that is already shown inside a side panel, so a flow opened
/// from within it (for example the sharing screen's terms dialog) floats
/// above the window instead of docking a second panel next to the first.
class AdaptivePanelSlot extends InheritedWidget {
  const AdaptivePanelSlot({super.key, required super.child});

  static bool inside(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AdaptivePanelSlot>() != null;

  @override
  bool updateShouldNotify(AdaptivePanelSlot oldWidget) => false;
}

/// Coordinates the one docked side panel at a time. [showAdaptivePanel]
/// docks through it on very wide screens; the workspace shell renders the
/// panel next to the main content and closes its details view in
/// [onPanelOpened], while opening the details view closes the panel, so only
/// one side panel is ever active.
class AdaptivePanelController extends ChangeNotifier {
  _DockedPanelRequest? _request;

  /// The open docked panel, if any.
  Widget? get panelWidget => _request?.widget;

  /// Whether a barrier tap may dismiss the open panel.
  bool get panelDismissible => _request?.dismissible ?? true;

  /// Set by the workspace shell: closes its details view, so a docking panel
  /// replaces it.
  void Function()? onPanelOpened;

  /// Opens [builder] as the docked side panel and completes with the value
  /// the flow pops its route with, or null when it is replaced or dismissed.
  Future<T?> open<T>(WidgetBuilder builder, {bool dismissible = true}) {
    onPanelOpened?.call();
    _request?.complete(null);
    final request = _DockedPanelRequest(builder, dismissible);
    _request = request;
    notifyListeners();
    return request.completer.future.then((value) => value as T?);
  }

  /// Closes the open panel, completing its future with [result]. Reached when
  /// the flow pops its own route, when a barrier tap dismisses the floating
  /// presentation, and when the details view replaces the panel.
  void close([Object? result]) {
    final request = _request;
    if (request == null) return;
    _request = null;
    notifyListeners();
    request.complete(result);
  }
}

/// Current render slot only. The controller keeps the Navigator request,
/// completion, and resize identity; the provider never opens a flow.
final adaptivePanelPresentation = Provider.autoDispose
    .family<({Widget widget, bool dismissible})?, AdaptivePanelController?>(
      (ref, controller) {
        if (controller == null) return null;
        return watchProjection(ref, controller, () {
          final widget = controller.panelWidget;
          return widget == null
              ? null
              : (widget: widget, dismissible: controller.panelDismissible);
        });
      },
    );

class _DockedPanelRequest {
  _DockedPanelRequest(this.builder, this.dismissible);
  final WidgetBuilder builder;
  final bool dismissible;
  final Completer<Object?> completer = Completer<Object?>();

  /// GlobalKey so the flow's state survives reparenting when a window resize
  /// switches the panel between docked, floating and full-screen.
  late final Widget widget = _DockedPanel(key: GlobalKey(), request: this);

  void complete(Object? result) {
    if (!completer.isCompleted) completer.complete(result);
  }
}

/// Hosts a docked flow in its own [Navigator], so the flow's Navigator.pop
/// closes the panel with a result exactly like the route-based presentations.
class _DockedPanel extends StatefulWidget {
  const _DockedPanel({super.key, required this.request});
  final _DockedPanelRequest request;
  @override
  State<_DockedPanel> createState() => _DockedPanelState();
}

class _DockedPanelState extends State<_DockedPanel> {
  late final Route<Object?> _route;

  @override
  void initState() {
    super.initState();
    _route = MaterialPageRoute<Object?>(builder: widget.request.builder);
    _route.popped.then((result) {
      if (!mounted) return;
      AdaptivePanelScope.maybeOf(context, listen: false)?.close(result);
    });
  }

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.surface,
    child: SafeArea(child: Navigator(onGenerateRoute: (_) => _route)),
  );
}

/// Provides the [AdaptivePanelController] to the app. The workspace shell
/// watches it to render the docked panel.
class AdaptivePanelScope extends StatefulWidget {
  const AdaptivePanelScope({super.key, required this.child});
  final Widget child;

  static AdaptivePanelController? maybeOf(
    BuildContext context, {
    bool listen = true,
  }) {
    if (listen) {
      return context
          .dependOnInheritedWidgetOfExactType<_AdaptivePanelInherited>()
          ?.notifier;
    }
    return (context
                .getElementForInheritedWidgetOfExactType<
                  _AdaptivePanelInherited
                >()
                ?.widget
            as _AdaptivePanelInherited?)
        ?.notifier;
  }

  @override
  State<AdaptivePanelScope> createState() => _AdaptivePanelScopeState();
}

class _AdaptivePanelScopeState extends State<AdaptivePanelScope> {
  final controller = AdaptivePanelController();
  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _AdaptivePanelInherited(
    controller: controller,
    child: widget.child,
  );
}

class _AdaptivePanelInherited
    extends InheritedNotifier<AdaptivePanelController> {
  const _AdaptivePanelInherited({
    required AdaptivePanelController controller,
    required super.child,
  }) : super(notifier: controller);
}

/// Lays out a side [panel] against [main] at [width]: floating over a dimmed
/// overlay on medium screens (the overlay blocks the main content; a tap on
/// it runs [onBarrierDismiss] when set), docked side by side with both fully
/// interactive on very wide ones. The full-screen presentation is the
/// caller's job: the panel simply replaces the page.
class AdaptiveSidePanelLayout extends StatelessWidget {
  const AdaptiveSidePanelLayout({
    super.key,
    required this.width,
    required this.main,
    required this.panel,
    this.onBarrierDismiss,
    this.dividerColor,
    this.rowKey,
  });

  final double width;
  final Widget main;
  final Widget panel;
  final VoidCallback? onBarrierDismiss;
  final Color? dividerColor;

  /// Key on the docked Row, kept stable for existing tests.
  final Key? rowKey;

  @override
  Widget build(BuildContext context) {
    if (adaptivePanelModeFor(width) == AdaptivePanelMode.floating) {
      return Stack(
        children: [
          main,
          Positioned.fill(
            child: ModalBarrier(
              color: Colors.black54,
              dismissible: onBarrierDismiss != null,
              onDismiss: onBarrierDismiss,
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: SizedBox(
              key: const Key('adaptive-side-panel'),
              width: adaptivePanelWidth(width),
              height: double.infinity,
              child: Material(
                elevation: 16,
                color: Theme.of(context).colorScheme.surface,
                child: AdaptivePanelSlot(child: panel),
              ),
            ),
          ),
        ],
      );
    }
    return Row(
      key: rowKey,
      children: [
        Expanded(child: main),
        VerticalDivider(
          width: 1,
          color: dividerColor ?? Theme.of(context).dividerColor,
        ),
        SizedBox(
          width: adaptivePanelWidth(width),
          child: AdaptivePanelSlot(child: panel),
        ),
      ],
    );
  }
}
