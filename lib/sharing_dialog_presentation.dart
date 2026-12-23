import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'native/native_contacts.dart';
import 'sharing_contract.dart';

class SharingTermsView {
  final AccessMode mode;
  final bool delegate, onlySelected;
  final Set<String> picked;
  final String error;

  SharingTermsView({
    required this.mode,
    required this.delegate,
    required Iterable<String> picked,
    this.onlySelected = false,
    this.error = '',
  }) : picked = Set.unmodifiable(picked);

  SharingTermsView changed({
    AccessMode? mode,
    bool? delegate,
    bool? onlySelected,
    Iterable<String>? picked,
    String? error,
  }) => SharingTermsView(
    mode: mode ?? this.mode,
    delegate: delegate ?? this.delegate,
    picked: picked ?? this.picked,
    onlySelected: onlySelected ?? this.onlySelected,
    error: error ?? this.error,
  );
}

final sharingTermsPresentation =
    NotifierProvider<SharingTermsPresentation, SharingTermsView>(
      () => throw StateError(
        'A sharing terms dialog requires its own draft scope',
      ),
    );

/// The dialog supplies the initial terms; no server state is changed here.
final class SharingTermsPresentation extends Notifier<SharingTermsView> {
  final SharingTermsView initial;
  SharingTermsPresentation(this.initial);

  @override
  SharingTermsView build() => initial;

  void setMode(AccessMode mode) => state = state.changed(mode: mode, error: '');
  void setDelegate(bool value) => state = state.changed(delegate: value);
  void setOnlySelected(bool value) =>
      state = state.changed(onlySelected: value);
  void setError(String text) => state = state.changed(error: text);
  void setPicked(String id, bool selected) {
    final picked = {...state.picked};
    if (selected) {
      picked.add(id);
    } else {
      picked.remove(id);
    }
    state = state.changed(picked: picked, error: '');
  }
}

typedef SharingContactView = ({
  bool offer,
  List<ContactEmailSuggestion> suggestions,
});

final sharingContactPresentation =
    NotifierProvider<SharingContactPresentation, SharingContactView>(
      SharingContactPresentation.new,
    );

/// Metadata from explicitly available contact suggestions, not the typed email
/// field or Android permission handle. The owning dialog cancels its debounce.
final class SharingContactPresentation extends Notifier<SharingContactView> {
  int _revision = 0;

  @override
  SharingContactView build() => (offer: false, suggestions: const []);

  int next() => ++_revision;
  bool isCurrent(int revision) => _revision == revision;

  void offer() => state = (offer: true, suggestions: const []);

  void show(int revision, List<ContactEmailSuggestion> suggestions) {
    if (isCurrent(revision)) {
      state = (offer: false, suggestions: List.unmodifiable(suggestions));
    }
  }

  void picked() {
    next();
    state = (offer: false, suggestions: const []);
  }
}

enum SharingCreationPhase { input, creating, completed, failed }

typedef SharingCreationView = ({SharingCreationPhase phase, String? error});

final sharingCreationPresentation =
    NotifierProvider<SharingCreationPresentation, SharingCreationView>(
      SharingCreationPresentation.new,
    );

/// Only the phase and a safe error. The result may own a one-time secret and
/// is held only by the dialog that displays it.
final class SharingCreationPresentation extends Notifier<SharingCreationView> {
  @override
  SharingCreationView build() =>
      (phase: SharingCreationPhase.input, error: null);

  bool begin() {
    if (state.phase == SharingCreationPhase.creating) return false;
    state = (phase: SharingCreationPhase.creating, error: null);
    return true;
  }

  void complete() =>
      state = (phase: SharingCreationPhase.completed, error: null);
  void fail(String error) =>
      state = (phase: SharingCreationPhase.failed, error: error);
}

enum SharingSecretNotice { copiedInstead, manualCopy }

typedef SharingSecretView = ({
  bool copied,
  bool sharing,
  SharingSecretNotice? notice,
});

final sharingSecretPresentation =
    NotifierProvider<SharingSecretPresentation, SharingSecretView>(
      SharingSecretPresentation.new,
    );

/// Copy/share presentation only. Neither the provider nor its notifier is
/// given the invite link, token, QR content, or clipboard operation.
final class SharingSecretPresentation extends Notifier<SharingSecretView> {
  @override
  SharingSecretView build() => (copied: false, sharing: false, notice: null);

  bool startSharing() {
    if (state.sharing) return false;
    state = (copied: state.copied, sharing: true, notice: null);
    return true;
  }

  void copied() =>
      state = (copied: true, sharing: state.sharing, notice: state.notice);
  void fallback(SharingSecretNotice notice) => state = (
    copied: state.copied || notice == SharingSecretNotice.copiedInstead,
    sharing: state.sharing,
    notice: notice,
  );
  void finishSharing() =>
      state = (copied: state.copied, sharing: false, notice: state.notice);
}
