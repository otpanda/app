import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Each modal owns a unique provider and route lifetime. Its draft can never
/// be shared with another dialog or retained on the account after dismissal.
NotifierProvider<ModalDraft<T>, T> modalDraft<T>(T initial) =>
    NotifierProvider.autoDispose(() => ModalDraft(initial));

final class ModalDraft<T> extends Notifier<T> {
  ModalDraft(this.initial);
  final T initial;

  @override
  T build() => initial;

  void update(T value) => state = value;
}
