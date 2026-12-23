import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'browser_session_contract.dart';

/// Server answer to GET /v1/manage/rules/capabilities. Only this exact shape is
/// believed: {version:1, rules:{available, managementAvailable,
/// disconnectPolicy}}, all strict booleans.
/// - available: create, review, edit and resume readiness.
/// - managementAvailable: reading and deleting existing rules (independent of
///   digest, retention and encryption readiness). False does not mean no rules.
/// - disconnectPolicy: only true allows the signed keep/delete choice on Gmail
///   disconnect.
class RulesCapability {
  const RulesCapability({
    required this.available,
    required this.managementAvailable,
    required this.disconnectPolicy,
  });
  final bool available, managementAvailable, disconnectPolicy;
  bool get showsRules => available || managementAvailable;
}

RulesCapability? parseRulesCapability(String text) {
  try {
    if (text.length > 1024) return null;
    final j = jsonDecode(text);
    if (j is! Map || j.length != 2 || j['version'] != 1) return null;
    final r = j['rules'];
    if (r is! Map ||
        r.length != 3 ||
        r['available'] is! bool ||
        r['managementAvailable'] is! bool ||
        r['disconnectPolicy'] is! bool) {
      return null;
    }
    return RulesCapability(
      available: r['available'] as bool,
      managementAvailable: r['managementAvailable'] as bool,
      disconnectPolicy: r['disconnectPolicy'] as bool,
    );
  } catch (_) {
    return null;
  }
}

/// One fresh probe. Null means unknown (failed, malformed, unexpected shape, or
/// no explicit disconnectPolicy). Never cached here, so an old answer cannot
/// outlive a session, account or config change.
Future<RulesCapability?> probeRulesCapability(RuleBridge bridge) async {
  try {
    return parseRulesCapability(await bridge.rulesCapabilities());
  } catch (_) {
    return null;
  }
}

/// Builds with a capability only after this widget's own probe answered with
/// the exact shape; unknown, failed and pending probes build with null, so no
/// dead control is shown. A late answer for a replaced bridge or a disposed widget is dropped.
class RulesCapable extends StatefulWidget {
  const RulesCapable({super.key, required this.bridge, required this.builder});
  final RuleBridge bridge;
  final Widget Function(BuildContext context, RulesCapability? capability)
  builder;
  @override
  State<RulesCapable> createState() => _RulesCapableState();
}

final class _RulesProbe {
  const _RulesProbe(this.bridge);
  final RuleBridge bridge;
}

final _capability = FutureProvider.autoDispose
    .family<RulesCapability?, _RulesProbe>((ref, probe) {
      return probeRulesCapability(probe.bridge);
    });

class _RulesCapableState extends State<RulesCapable> {
  final _providers = ProviderContainer();
  late _RulesProbe _probe = _RulesProbe(widget.bridge);

  @override
  void didUpdateWidget(RulesCapable oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.bridge, widget.bridge)) {
      _probe = _RulesProbe(widget.bridge);
    }
  }

  @override
  void dispose() {
    _providers.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) =>
          widget.builder(context, ref.watch(_capability(_probe)).asData?.value),
    ),
  );
}
