import 'package:material_ui/material_ui.dart';

/// Keeps a settings section that needs the server visible but not usable while
/// the connection is down. It adds no layout of its own, and nothing about the
/// section changes when online.
class OfflineGate extends StatelessWidget {
  const OfflineGate({super.key, required this.offline, required this.child});

  final bool offline;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!offline) return child;
    return IgnorePointer(
      key: const Key('offline-gate-blocker'),
      child: ExcludeFocus(child: Opacity(opacity: 0.5, child: child)),
    );
  }
}
