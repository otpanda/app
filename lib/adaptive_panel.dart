import 'package:material_ui/material_ui.dart';

/// Breakpoint between the full-screen and side-panel presentations, matching
/// the workspace shell's desktop cutoff.
const adaptivePanelBreakpoint = 700.0;

/// Presents a flow as a full-screen view on narrow screens and an end-docked
/// side panel on wide ones (desktop and web), so dialogs that outgrow a small
/// centered box get room without two separate layouts.
///
/// The child is usually an [AdaptivePanel], which gives both presentations
/// the same header, scrolling body and action footer. Popping the route
/// (Navigator.pop) closes either presentation with the given result.
Future<T?> showAdaptivePanel<T>({
  required BuildContext context,
  required WidgetBuilder builder,
}) {
  final wide = MediaQuery.sizeOf(context).width > adaptivePanelBreakpoint;
  return showGeneralDialog<T>(
    context: context,
    // Tapping outside closes the flow like the dialog it replaces; a flow
    // that must finish (a save in flight) guards this with PopScope.
    barrierDismissible: true,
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
      final width = MediaQuery.sizeOf(context).width;
      return Align(
        alignment: Alignment.centerRight,
        child: SizedBox(
          key: const Key('adaptive-side-panel'),
          width: (width * 0.42).clamp(360.0, 520.0),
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
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                for (var i = 0; i < actions.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  actions[i],
                ],
              ],
            ),
          ),
      ],
    );
  }
}
