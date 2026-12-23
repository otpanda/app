import 'otp_notice.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'app_theme.dart';
import 'display_settings_presentation.dart';
import 'settings_hub.dart';
import 'theme_choice.dart';
import 'theme_controller.dart';
import 'tile_display_preference.dart';

/// Device-local settings only. Account logout does not reset these choices.
class DisplaySettings extends StatelessWidget {
  const DisplaySettings({
    super.key,
    required this.preference,
    this.onChanged,
    this.theme,
  });
  final TileDisplayPreference preference;

  /// Appearance choice. Defaults to the app-wide controller.
  final ThemeController? theme;
  final VoidCallback? onChanged;
  @override
  Widget build(BuildContext context) => _DisplayPanel(
    key: ValueKey((preference, theme ?? appThemeController)),
    preference: preference,
    theme: theme ?? appThemeController,
    onChanged: onChanged,
  );
}

class _DisplayPanel extends StatefulWidget {
  const _DisplayPanel({
    super.key,
    required this.preference,
    required this.theme,
    this.onChanged,
  });
  final TileDisplayPreference preference;
  final ThemeController theme;
  final VoidCallback? onChanged;

  @override
  State<_DisplayPanel> createState() => _DisplaySettingsState();
}

class _DisplaySettingsState extends State<_DisplayPanel> {
  final _providers = ProviderContainer();
  DisplaySettingsPresentation get _view =>
      _providers.read(displaySettingsPresentation.notifier);
  int _themeRequest = 0;

  Future<void> changeTheme(ThemeChoice choice) async {
    if (!mounted) return;
    final request = ++_themeRequest;
    _view.setThemeError(null);
    try {
      await widget.theme.set(choice);
    } catch (_) {
      if (mounted && request == _themeRequest) {
        _view.setThemeError('Could not save the theme. Try again.');
      }
    }
  }

  @override
  void initState() {
    super.initState();
    widget.preference.load().then((_) {
      if (mounted) _view.loaded();
    });
  }

  @override
  void dispose() {
    _providers.dispose();
    super.dispose();
  }

  Future<void> change(bool enabled) async {
    if (!mounted) return;
    final preference = widget.preference;
    if (preference.showTags == enabled || !_view.beginSave()) return;
    String? error;
    try {
      await preference.setShowTags(enabled);
      if (mounted) widget.onChanged?.call();
    } catch (_) {
      error = 'Could not save this setting. Try again.';
    } finally {
      if (mounted) {
        _view.finishSave(error: error);
      }
    }
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    container: _providers,
    child: Consumer(
      builder: (context, ref, _) => _buildPanel(
        context,
        ref.watch(displaySettingsPresentation),
        ref.watch(themeChoicePresentation(widget.theme)),
        ref.watch(tileTagsPresentation(widget.preference)),
      ),
    ),
  );

  Widget _buildPanel(
    BuildContext context,
    DisplaySettingsView view,
    ThemeChoice themeChoice,
    bool showTags,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      settingsCard('Theme', [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LayoutBuilder(
              builder: (context, constraints) {
                final style = SegmentedButtonTheme.of(context).style;
                final labelStyle =
                    style?.textStyle?.resolve({}) ??
                    Theme.of(context).textTheme.labelLarge;
                final iconSize = style?.iconSize?.resolve({}) ?? 18.0;
                final label = TextPainter(
                  textDirection: Directionality.of(context),
                  textScaler: MediaQuery.textScalerOf(context),
                );
                var longest = 0.0;
                for (final choice in ThemeChoice.values) {
                  label.text = TextSpan(text: choice.label, style: labelStyle);
                  label.layout();
                  if (label.width > longest) longest = label.width;
                }
                label.dispose();
                // Horizontal segments are equal width. Reserve the icon,
                // an 8px gap and up to 28px of horizontal button padding.
                final widthPerOption = longest.ceil() + iconSize + 8 + 28;
                final fitsInRow =
                    constraints.maxWidth >=
                    widthPerOption * ThemeChoice.values.length;
                return SizedBox(
                  width: fitsInRow ? null : double.infinity,
                  child: SegmentedButton<ThemeChoice>(
                    key: const Key('theme-choice'),
                    direction: fitsInRow ? Axis.horizontal : Axis.vertical,
                    style: fitsInRow
                        ? null
                        : const ButtonStyle(
                            shape: WidgetStatePropertyAll(
                              RoundedRectangleBorder(
                                borderRadius: BorderRadius.all(
                                  Radius.circular(18),
                                ),
                              ),
                            ),
                          ),
                    showSelectedIcon: false,
                    segments: [
                      for (final c in ThemeChoice.values)
                        ButtonSegment(
                          value: c,
                          label: Text(c.label),
                          icon: Icon(switch (c) {
                            ThemeChoice.system =>
                              Icons.brightness_auto_outlined,
                            ThemeChoice.light => Icons.light_mode_outlined,
                            ThemeChoice.dark => Icons.dark_mode_outlined,
                          }),
                        ),
                    ],
                    selected: {themeChoice},
                    onSelectionChanged: (s) => changeTheme(s.first),
                  ),
                );
              },
            ),
            if (view.themeError != null)
              Padding(
                padding: const EdgeInsets.only(top: 8, bottom: 8),
                child: Text(
                  view.themeError!,
                  key: const Key('theme-save-error'),
                  style: TextStyle(color: context.pal.danger),
                ),
              ),
          ],
        ),
      ]),
      settingsCard('Account tiles', [
        SwitchListTile(
          key: const Key('show-tile-tags'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Show tags on account tiles'),
          value: showTags,
          onChanged: view.loading || view.saving ? null : change,
        ),
        if (view.loading || view.saving) const LinearProgressIndicator(),
        if (view.error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: OtpNotice(
              message: view.error!,
              key: const Key('display-save-error'),
              dismiss: OtpNoticeDismiss.manual,
            ),
          ),
      ]),
    ],
  );
}
