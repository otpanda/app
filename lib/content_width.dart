import 'package:material_ui/material_ui.dart';

/// Widest a full-screen form or list page grows on desktop and web. Matches
/// the dialogs and the phone sign-in page. Narrow screens are unaffected.
const double pageContentMaxWidth = 560;

/// Keeps a full-screen page's content in one centered column.
class ContentWidth extends StatelessWidget {
  const ContentWidth({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: pageContentMaxWidth),
      child: child,
    ),
  );
}
