import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'browser_session_contract.dart';
import 'codes/time_presentation.dart';
import 'session_contract.dart';

typedef ExtensionPopupViewState = ({
  bool booting,
  bool busy,
  bool loading,
  bool loaded,
  bool liveLost,
  List<ManagedEntry> entries,
  List<ReceivedCode> codes,
  String message,
  String copiedFor,
});

final extensionPopupPresentation =
    NotifierProvider<ExtensionPopupPresentation, ExtensionPopupViewState>(
      ExtensionPopupPresentation.new,
    );

/// The widget still asks the worker bridge whether a session is current. The
/// frame projection cannot grant access or start a read.
final extensionPopupSignedIn = Provider.autoDispose
    .family<bool, BrowserSessionBridge>((ref, bridge) {
      ref.watch(extensionPopupPresentation);
      ref.watch(codesDisplayPulse);
      return bridge.status == 'restored';
    });

final class ExtensionPopupRow {
  final ReceivedCode code;
  final String service, account;
  final int remaining;
  const ExtensionPopupRow(
    this.code,
    this.service,
    this.account,
    this.remaining,
  );
}

/// A typed, redacted code object and its matching entry label, projected only
/// inside the popup. The clock changes the display, never network cadence.
final extensionPopupRows = Provider.autoDispose
    .family<List<ExtensionPopupRow>, int>((ref, now) {
      final (entries, codes) = ref.watch(
        extensionPopupPresentation.select((view) => (view.entries, view.codes)),
      );
      final names = {for (final entry in entries) entry.id: entry};
      return List.unmodifiable([
        for (final code in codes)
          if (code.active(now))
            ExtensionPopupRow(
              code,
              names[code.entryId]?.service ?? 'Code',
              names[code.entryId]?.account ?? '',
              code.expiresAt - now,
            ),
      ]);
    });

/// Popup-lifetime presentation. The worker remains the sole session owner;
/// no authorization data, clipboard calls or transport are held here.
final class ExtensionPopupPresentation
    extends Notifier<ExtensionPopupViewState> {
  @override
  ExtensionPopupViewState build() => (
    booting: true,
    busy: false,
    loading: false,
    loaded: false,
    liveLost: false,
    entries: const [],
    codes: const [],
    message: '',
    copiedFor: '',
  );

  void ready() => _change(booting: false);
  void busy(bool value) => _change(busy: value);
  void loading(bool value) => _change(loading: value);
  void connectionLost(bool value) => _change(liveLost: value);
  void rowCopied(String entryId) => _change(copiedFor: entryId);
  void say(String message) => _change(message: message);
  void rows(List<ManagedEntry> entries, List<ReceivedCode> codes) => _change(
    loaded: true,
    entries: List.unmodifiable(entries),
    codes: List.unmodifiable(codes),
    message: '',
  );

  void reset() => _change(
    busy: false,
    loading: false,
    loaded: false,
    liveLost: false,
    entries: const [],
    codes: const [],
    message: '',
    copiedFor: '',
  );

  void _change({
    bool? booting,
    bool? busy,
    bool? loading,
    bool? loaded,
    bool? liveLost,
    List<ManagedEntry>? entries,
    List<ReceivedCode>? codes,
    String? message,
    String? copiedFor,
  }) => state = (
    booting: booting ?? state.booting,
    busy: busy ?? state.busy,
    loading: loading ?? state.loading,
    loaded: loaded ?? state.loaded,
    liveLost: liveLost ?? state.liveLost,
    entries: entries ?? state.entries,
    codes: codes ?? state.codes,
    message: message ?? state.message,
    copiedFor: copiedFor ?? state.copiedFor,
  );
}
