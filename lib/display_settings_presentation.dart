import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'account_security/listenable_projection.dart';
import 'theme_choice.dart';
import 'theme_controller.dart';
import 'tile_display_preference.dart';

typedef DisplaySettingsView = ({
  bool loading,
  bool saving,
  String? error,
  String? themeError,
});

final themeChoicePresentation = Provider.autoDispose
    .family<ThemeChoice, ThemeController>(
      (ref, theme) => watchProjection(ref, theme, () => theme.choice),
    );

final displaySettingsPresentation =
    NotifierProvider<DisplaySettingsPresentation, DisplaySettingsView>(
      DisplaySettingsPresentation.new,
    );

final tileTagsPresentation = Provider.autoDispose
    .family<bool, TileDisplayPreference>(
      (ref, preference) =>
          watchProjection(ref, preference, () => preference.showTags),
    );

/// Per-panel display and errors. Preference persistence is still authoritative.
final class DisplaySettingsPresentation extends Notifier<DisplaySettingsView> {
  @override
  DisplaySettingsView build() =>
      (loading: true, saving: false, error: null, themeError: null);

  void loaded() => state = (
    loading: false,
    saving: false,
    error: null,
    themeError: state.themeError,
  );

  bool beginSave() {
    if (state.loading || state.saving) return false;
    state = (
      loading: false,
      saving: true,
      error: null,
      themeError: state.themeError,
    );
    return true;
  }

  void finishSave({String? error}) => state = (
    loading: false,
    saving: false,
    error: error,
    themeError: state.themeError,
  );

  void setThemeError(String? error) => state = (
    loading: state.loading,
    saving: state.saving,
    error: state.error,
    themeError: error,
  );
}
