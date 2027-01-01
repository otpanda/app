import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Whether the organization (tags and pins) is loaded, and whether a read is
/// running. The page used to keep both in its own State, which meant only the
/// page could see them and every change rebuilt the whole screen (app#669).
@immutable
class OrganizationFrame {
  const OrganizationFrame({
    this.ready = false,
    this.busy = false,
    this.loadLanded = false,
  });

  final bool ready;
  final bool busy;

  /// Whether the last section load actually read the organization. False when
  /// it returned early (unmounted, not restored, already busy) and false when
  /// the read failed, so a caller can tell "I refreshed it" from "there was
  /// nothing to refresh" (app#725 review).
  final bool loadLanded;

  OrganizationFrame copyWith({bool? ready, bool? busy, bool? loadLanded}) =>
      OrganizationFrame(
        ready: ready ?? this.ready,
        busy: busy ?? this.busy,
        loadLanded: loadLanded ?? this.loadLanded,
      );
}

final organizationFrame =
    NotifierProvider<OrganizationFrameController, OrganizationFrame>(
      OrganizationFrameController.new,
    );

class OrganizationFrameController extends Notifier<OrganizationFrame> {
  @override
  OrganizationFrame build() => const OrganizationFrame();

  /// Returns true when ready or busy actually changed.
  bool frame({bool? ready, bool? busy}) {
    final next = state.copyWith(ready: ready, busy: busy);
    final changed = next.ready != state.ready || next.busy != state.busy;
    if (changed) state = next;
    return changed;
  }

  void loadLanded(bool value) {
    if (state.loadLanded == value) return;
    state = state.copyWith(loadLanded: value);
  }
}
