import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'sharing_contract.dart';

typedef SharingPageView = ({
  List<SharingContact>? contacts,
  List<PendingInvite> invites,
  String loadError,
  List<MachineProfileInfo>? machineProfiles,
  List<MachineEntry> machineEntries,
  String machineError,
  bool busy,
  String notice,
});

enum SharingRead { people, machines }

final sharingPagePresentation =
    NotifierProvider<SharingPagePresentation, SharingPageView>(
      SharingPagePresentation.new,
    );

/// Classify the loaded metadata at the frame's display time. Does not
/// schedule timers, refetch data, or affect actual expiry.
final sharingTokenActivity = Provider.autoDispose
    .family<Map<MachineTokenInfo, bool>, int>((ref, now) {
      final profiles = ref.watch(
        sharingPagePresentation.select((v) => v.machineProfiles),
      );
      return Map.unmodifiable({
        for (final profile in profiles ?? const <MachineProfileInfo>[])
          for (final token in profile.tokens) token: token.activeAt(now),
      });
    });

/// Account-scoped visible metadata. No invite link, machine secret or transport.
final class SharingPagePresentation extends Notifier<SharingPageView> {
  final _reads = <SharingRead, Object>{};

  @override
  SharingPageView build() => (
    contacts: null,
    invites: const [],
    loadError: '',
    machineProfiles: null,
    machineEntries: const [],
    machineError: '',
    busy: false,
    notice: '',
  );

  Object startRead(SharingRead section) {
    final run = _reads[section] = Object();
    if (section == SharingRead.people) {
      if (state.loadError.isNotEmpty) _update(loadError: '');
    } else if (state.machineError.isNotEmpty) {
      _update(machineError: '');
    }
    return run;
  }

  bool current(SharingRead section, Object run) =>
      identical(_reads[section], run);

  void people(
    Object run,
    List<SharingContact> contacts,
    List<PendingInvite> invites,
  ) {
    if (!current(SharingRead.people, run)) return;
    _update(
      contacts: List.unmodifiable(contacts),
      invites: List.unmodifiable(invites),
      loadError: '',
    );
  }

  void machines(
    Object run,
    List<MachineProfileInfo> profiles,
    List<MachineEntry> entries,
  ) {
    if (!current(SharingRead.machines, run)) return;
    _update(
      machineProfiles: List.unmodifiable(
        profiles.where((p) => p.revokedAt == null),
      ),
      machineEntries: List.unmodifiable(entries),
      machineError: '',
    );
  }

  void fail(SharingRead section, Object run, String text) {
    if (!current(section, run)) return;
    if (section == SharingRead.people) {
      _update(loadError: text);
    } else {
      _update(machineError: text);
    }
  }

  bool startChange() {
    if (state.busy) return false;
    _update(busy: true, notice: '');
    return true;
  }

  void finishChange() => _update(busy: false);
  void say(String notice) => _update(notice: notice);

  void _update({
    List<SharingContact>? contacts,
    List<PendingInvite>? invites,
    String? loadError,
    List<MachineProfileInfo>? machineProfiles,
    List<MachineEntry>? machineEntries,
    String? machineError,
    bool? busy,
    String? notice,
  }) => state = (
    contacts: contacts ?? state.contacts,
    invites: invites ?? state.invites,
    loadError: loadError ?? state.loadError,
    machineProfiles: machineProfiles ?? state.machineProfiles,
    machineEntries: machineEntries ?? state.machineEntries,
    machineError: machineError ?? state.machineError,
    busy: busy ?? state.busy,
    notice: notice ?? state.notice,
  );
}
