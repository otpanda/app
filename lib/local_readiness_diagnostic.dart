import 'package:material_ui/material_ui.dart';

// Opt-in diagnostics only. No persistent storage, telemetry or new native reads.
class LocalReadinessDiagnostic {
  final value = ValueNotifier<LocalReadinessOutcome>(
    const LocalReadinessOutcome(),
  );
  int _generation = 0;

  LocalReadinessAttempt begin() {
    final generation = ++_generation;
    value.value = const LocalReadinessOutcome();
    return LocalReadinessAttempt._((next) {
      if (generation == _generation) value.value = next;
    });
  }

  void clear() {
    _generation++;
    value.value = const LocalReadinessOutcome();
  }

  void dispose() {
    _generation++;
    value.dispose();
  }
}

// Only booleans can reach the view. Unknown includes an unanswered or
// skipped stage; it is deliberately different from a checked negative.
class LocalReadinessOutcome {
  const LocalReadinessOutcome({
    this.admission,
    this.workspace,
    this.seed,
    this.display,
  });
  final bool? admission, workspace, seed, display;
}

class LocalReadinessAttempt {
  LocalReadinessAttempt._(this._emit);
  final void Function(LocalReadinessOutcome) _emit;
  bool? _admission, _workspace, _seed, _display;

  void update({bool? admission, bool? workspace, bool? seed, bool? display}) {
    _admission = admission ?? _admission;
    _workspace = workspace ?? _workspace;
    _seed = seed ?? _seed;
    _display = display ?? _display;
    _emit(
      LocalReadinessOutcome(
        admission: _admission,
        workspace: _workspace,
        seed: _seed,
        display: _display,
      ),
    );
  }
}

class LocalReadinessDiagnosticCard extends StatelessWidget {
  const LocalReadinessDiagnosticCard(this.diagnostic, {super.key});
  final LocalReadinessDiagnostic diagnostic;

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<LocalReadinessOutcome>(
        valueListenable: diagnostic.value,
        builder: (context, result, _) {
          String answer(bool? v) => switch (v) {
            true => 'Yes',
            false => 'No',
            null => 'Unknown',
          };
          return Card(
            margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Offline readiness check',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 14,
                    runSpacing: 4,
                    children: [
                      Text('Setup matches: ${answer(result.admission)}'),
                      Text('Workspace open: ${answer(result.workspace)}'),
                      Text('Saved key eligible: ${answer(result.seed)}'),
                      Text('Local code ready: ${answer(result.display)}'),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      );
}
