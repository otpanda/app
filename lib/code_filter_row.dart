import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'codes/filter_panel_presentation.dart';
import 'codes/interaction_presentation.dart';

/// Input order is deliberate: the caller owns product-specific sorting.
/// This component only moves selected choices first, preserving that order.
class CodeFilterChoice {
  const CodeFilterChoice(this.id, this.label);
  final String id, label;
}

/// One selection set drives both surfaces. No filtering/matching is inferred.
class CodeFilterRow extends StatelessWidget {
  const CodeFilterRow({
    super.key,
    required this.choices,
    required this.selection,
  });
  final List<CodeFilterChoice> choices;
  final ProviderContainer selection;

  List<CodeFilterChoice> ordered(Set<String> selected) => [
    ...choices.where((c) => selected.contains(c.id)),
    ...choices.where((c) => !selected.contains(c.id)),
  ];

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: selection,
    child: Consumer(
      builder: (context, ref, _) =>
          _layout(ref.watch(codesInteraction.select((view) => view.filters))),
    ),
  );

  Widget _layout(Set<String> selected) => LayoutBuilder(
    builder: (context, constraints) {
      final session = CodesFilterSession(selection);
      final items = ordered(selected);
      const gap = 8.0;
      final style =
          Theme.of(context).textTheme.labelLarge ??
          const TextStyle(fontSize: 14);
      double textWidth(String label) {
        final painter = TextPainter(
          text: TextSpan(text: label, style: style),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout();
        final width = painter.width;
        painter.dispose();
        return width;
      }

      String moreLabel(List<CodeFilterChoice> hidden, {bool compact = false}) {
        final count = hidden.where((c) => selected.contains(c.id)).length;
        return '${hidden.length} more${count > 0 && !compact ? ' · $count selected' : ''}';
      }

      // Explicit chip padding makes measurement match the rendered chips.
      final widths = [
        for (final item in items)
          textWidth(item.label).ceilToDouble() +
              25 +
              (selected.contains(item.id)
                  ? MediaQuery.textScalerOf(context).scale(24)
                  : 0),
      ];
      double occupied(int count) =>
          widths.take(count).fold(0.0, (a, b) => a + b) +
          (count > 0 ? (count - 1) * gap : 0);
      var count = items.length;
      var moreWidth = 0.0;
      if (occupied(count) > constraints.maxWidth) {
        // Try the whole row first. Reserve a compact overflow control only
        // when at least one chip genuinely does not fit.
        for (count = items.length - 1; count >= 0; count--) {
          // Slack beyond the chip's own padding: chips scale their label
          // padding with the text size and add a border, and a label that
          // is a little too wide is clipped with an ellipsis.
          moreWidth =
              (textWidth(moreLabel(items.skip(count).toList())).ceilToDouble() +
                      25 +
                      12)
                  .clamp(0.0, constraints.maxWidth);
          if (occupied(count) + (count > 0 ? gap : 0) + moreWidth <=
              constraints.maxWidth) {
            break;
          }
        }
      }
      final visible = items.take(count < 0 ? 0 : count).toList();
      final hidden = items.skip(visible.length).toList();
      // When even the whole row cannot hold the long label, drop the
      // selected count rather than clip the label.
      final compactMore =
          hidden.isNotEmpty &&
          visible.isEmpty &&
          textWidth(moreLabel(hidden)).ceilToDouble() + 37 >
              constraints.maxWidth;
      return Row(
        children: [
          for (final item in visible)
            Padding(
              padding: EdgeInsets.only(
                right: item != visible.last || hidden.isNotEmpty ? gap : 0,
              ),
              child: _chip(item, style, selected, session),
            ),
          if (hidden.isNotEmpty)
            // Sized by its label, up to the space left in the row, so the
            // label is never clipped by an estimate.
            Flexible(
              // An ActionChip with the same padding as the filter chips, so its height always matches them.
              child: ActionChip(
                key: const Key('code-filter-more'),
                label: Text(
                  moreLabel(hidden, compact: compactMore),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                labelStyle: style,
                padding: const EdgeInsets.all(4),
                labelPadding: const EdgeInsets.symmetric(horizontal: 8),
                onPressed: () => _more(context, selected, session),
              ),
            ),
        ],
      );
    },
  );

  Widget _chip(
    CodeFilterChoice c,
    TextStyle style,
    Set<String> selected,
    CodesFilterSession session,
  ) => FilterChip(
    key: ValueKey('filter-${c.id}'),
    label: Text(c.label),
    labelStyle: style,
    padding: const EdgeInsets.all(4),
    labelPadding: const EdgeInsets.symmetric(horizontal: 8),
    selected: selected.contains(c.id),
    onSelected: (enabled) => session.choose(c.id, enabled),
  );

  Future<void> _more(
    BuildContext context,
    Set<String> selected,
    CodesFilterSession session,
  ) async {
    if (session.selection == null) return;
    final frozenOrder = ordered(selected);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => ProviderScope(
        child: Consumer(
          builder: (context, ref, _) {
            final current = ref.watch(overflowFilterSelection(session));
            if (current == null) {
              return AlertDialog(
                title: const Text('Filters'),
                content: const Text(
                  'The Codes workspace changed. Reopen Filters for the current workspace.',
                ),
                actions: [
                  FilledButton(
                    onPressed: () => Navigator.pop(dialogContext),
                    child: const Text('Done'),
                  ),
                ],
              );
            }
            return AlertDialog(
              constraints: const BoxConstraints(maxWidth: 520),
              title: const Text('Filters'),
              content: SizedBox(
                width: 460,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final c in frozenOrder)
                            FilterChip(
                              key: ValueKey('dialog-filter-${c.id}'),
                              label: Text(c.label),

                              padding: const EdgeInsets.all(4),
                              labelPadding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              selected: current.contains(c.id),
                              onSelected: (enabled) =>
                                  session.choose(c.id, enabled),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: session.clear,
                  child: const Text('Clear all'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const Text('Done'),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
