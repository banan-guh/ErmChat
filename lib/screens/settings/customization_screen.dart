import 'package:material_ui/material_ui.dart';

import '../../l10n/l10n.dart';
import '../../theme_colors.dart';
import '../../util/layout_density.dart';
import '../../util/timestamp_formatter.dart';
import '../../widgets/dialogs.dart';
import '../../widgets/sheet_grabber.dart';
import 'custom_layout_screen.dart';
import 'prefs_tiles.dart';
import 'settings_page.dart';
import 'setting_info.dart';
import 'settings_search.dart';
import '../../widgets/design_tokens.dart';
import '../../util/settings.dart';

class CustomizationScreen extends StatefulWidget {
  const CustomizationScreen({super.key, this.onEditLayout});

  /// Asks the home screen to enter layout edit mode.
  final VoidCallback? onEditLayout;

  @override
  State<CustomizationScreen> createState() => _CustomizationScreenState();
}

class _CustomizationScreenState extends State<CustomizationScreen> {
  ThemeMode get _themeMode => Settings.themeMode.value;

  String get _accentKey => Settings.accentColor.value;

  bool get _customLayoutEnabled => Settings.customLayoutEnabled.value;

  Future<void> _pickTheme(BuildContext context) async {
    final mode = await showSettingsSheet<ThemeMode>(context, (_) => _ThemePickerSheet(current: _themeMode));
    if (mode == null || !mounted || mode == _themeMode) return;
    await Settings.themeMode.set(mode);
  }

  LayoutDensity get _layoutDensity => Settings.layoutDensity.value;

  Future<void> _pickLayoutDensity(BuildContext context) async {
    final picked = await showSettingsSheet<LayoutDensity>(
      context,
      scrollControlled: true,
      (_) => _LayoutPickerSheet(
        current: _layoutDensity,
        customEnabled: _customLayoutEnabled,
        onCustom: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const CustomLayoutScreen())),
      ),
    );
    if (picked == null || !mounted || picked == _layoutDensity) return;
    await Settings.layoutDensity.set(picked);
  }

  Future<void> _setAccentColor(String key) async {
    if (key == _accentKey) return;
    await Settings.accentColor.set(key);
  }

  String get _timestampFormat => Settings.timestampFormat.value;

  Future<void> _pickTimestampFormat() async {
    final l = context.l10n;
    final now = DateTime.now();
    final current = _timestampFormat;
    final selected = await showChoiceDialog<String>(
      context,
      title: l.timestampFormatTitle,
      value: current,
      height: 420,
      options: [for (final fmt in kTimestampFormats) (fmt, fmt, l.timestampExample(formatTimestamp(now, fmt)))],
    );
    if (selected == null || selected == current) return;
    await Settings.timestampFormat.set(selected);
  }

  int get _fontWeight => Settings.chatFontWeight.value;

  Future<void> _pickFontWeight() async {
    final l = context.l10n;
    final selected = await showChoiceDialog<int>(
      context,
      title: Settings.chatFontWeight.titleOf(l),
      value: _fontWeight,
      options: [
        (400, l.fontWeightNormal, ''),
        (500, l.fontWeightMedium, ''),
        (600, l.fontWeightSemibold, ''),
        (700, l.fontWeightBold, ''),
      ],
    );
    if (selected == null || selected == _fontWeight) return;
    await Settings.chatFontWeight.set(selected);
  }

  /// The accent color presets under their own label.
  Widget _accentSection(AppLocalizations l, String accentKey) {
    return SettingAnchor(
      Settings.accentColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Text(
              Settings.accentColor.titleOf(l),
              style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                for (final entry in kAccentPresets.entries)
                  _AccentSwatch(
                    key: ValueKey('accent_${entry.key}'),
                    color: entry.value,
                    selected: entry.key == accentKey,
                    onTap: () => _setAccentColor(entry.key),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return SettingsPage(
      title: Text(l.pageAppearance),
      body: ListenableBuilder(
        listenable: Listenable.merge([
          Settings.themeMode,
          Settings.accentColor,
          Settings.customLayoutEnabled,
          Settings.layoutDensity,
          Settings.showTimestamps,
          Settings.timestampFormat,
          Settings.chatFontWeight,
        ]),
        builder: (context, _) {
          final themeMode = Settings.themeMode.value;
          final accentKey = Settings.accentColor.value;
          final customEnabled = Settings.customLayoutEnabled.value;
          final density = Settings.layoutDensity.value;
          final fontWeight = Settings.chatFontWeight.value;
          final timestampFormat = Settings.timestampFormat.value;
          final fontSizeTitle = Settings.chatFontSize.titleOf(l);
          return ListView(
            children: [
              SettingsSectionHeader(l.sectionTheme),
              SettingNavTile(
                Settings.themeMode,
                icon: Icons.brightness_medium,
                subtitle: switch (themeMode) {
                  ThemeMode.system => l.themeSystem,
                  ThemeMode.light => l.themeLight,
                  ThemeMode.dark => l.themeDark,
                },
                onTap: () => _pickTheme(context),
              ),
              _accentSection(l, accentKey),
              const TrueDarkTile(),
              SettingsSectionHeader(l.sectionLayout),
              SettingNavTile(
                Settings.layoutDensity,
                icon: Icons.view_compact,
                subtitle: customEnabled
                    ? l.layoutCustom
                    : switch (density) {
                        LayoutDensity.auto => isCompactLayout(context) ? l.layoutAutoCompact : l.layoutAutoFull,
                        LayoutDensity.compact => l.layoutCompact,
                        LayoutDensity.full => l.layoutFull,
                      },
                onTap: () => _pickLayoutDensity(context),
              ),
              SettingAnchor.row(
                SettingsRow.editLayout,
                child: ListTile(
                  title: Text(SettingsRow.editLayout.titleOf(l)),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () {
                    widget.onEditLayout?.call();
                    Navigator.of(context).popUntil((r) => r.isFirst);
                  },
                ),
              ),
              SettingSwitch(Settings.haptics, secondary: const Icon(Icons.vibration)),
              SettingsSectionHeader(l.sectionChatDisplay),
              SettingAnchor(
                Settings.chatFontSize,
                child: PrefsSliderTile(
                  label: (v) => '$fontSizeTitle: ${v.round()}',
                  min: 8,
                  max: 24,
                  divisions: 16,
                  defaultValue: 14,
                  read: () => Settings.chatFontSize.value,
                  write: (v) => Settings.chatFontSize.set(v),
                ),
              ),
              SettingNavTile(
                Settings.chatFontWeight,
                icon: Icons.format_bold,
                subtitle: switch (fontWeight) {
                  500 => l.fontWeightMedium,
                  600 => l.fontWeightSemibold,
                  700 => l.fontWeightBold,
                  _ => l.fontWeightNormal,
                },
                onTap: _pickFontWeight,
              ),
              SettingSwitch(Settings.showTimestamps, secondary: const Icon(Icons.schedule)),
              ValueListenableBuilder(
                valueListenable: Settings.showTimestamps,
                builder: (context, show, _) => SettingNavTile(
                  Settings.timestampFormat,
                  icon: Icons.access_time,
                  subtitle: timestampFormat,
                  enabled: show,
                  onTap: _pickTimestampFormat,
                ),
              ),
              SettingSwitch(Settings.checkeredMessages, subtitle: l.checkeredHint),
              SettingSwitch(Settings.lineSeparator),
              SettingsSectionHeader(l.sectionDisplay),
              const KeepScreenOnTile(),
              SettingsSectionHeader(l.sectionNavigation),
              SettingSwitch(Settings.fastChannelSnap),
              SettingSwitch(Settings.reopenLastChannel),
            ],
          );
        },
      ),
    );
  }
}

class _AccentSwatch extends StatelessWidget {
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  const _AccentSwatch({super.key, required this.color, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final onColor = ThemeData.estimateBrightnessForColor(color) == Brightness.dark ? Colors.white : Colors.black;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(Radii.large),
      child: AnimatedContainer(
        duration: Motion.fast,
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: selected
              ? Border.all(color: onColor, width: 3)
              : Border.all(color: Theme.of(context).dividerColor, width: 1),
        ),
        child: selected ? Icon(Icons.check, size: 20, color: onColor) : null,
      ),
    );
  }
}

class _ThemePickerSheet extends StatelessWidget {
  final ThemeMode current;

  const _ThemePickerSheet({required this.current});

  static Map<ThemeMode, (IconData, String)> _options(AppLocalizations l) => {
    ThemeMode.system: (Icons.brightness_auto, l.themeSystem),
    ThemeMode.light: (Icons.light_mode_outlined, l.themeLight),
    ThemeMode.dark: (Icons.dark_mode_outlined, l.themeDark),
  };

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final primary = Theme.of(context).colorScheme.primary;
    final options = _options(l);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SheetGrabber(),
          const SizedBox(height: 8),
          for (final entry in options.entries)
            ListTile(
              leading: Icon(entry.value.$1),
              title: Text(entry.value.$2),
              trailing: entry.key == current ? Icon(Icons.check, color: primary) : null,
              onTap: () => Navigator.pop(context, entry.key),
            ),
        ],
      ),
    );
  }
}

/// Layout picker sheet. Mirrors the theme picker, plus a Custom row that
/// opens the custom layout screen. While custom is on the density rows grey
/// out, and Custom stays open so it can be turned off.
class _LayoutPickerSheet extends StatelessWidget {
  final LayoutDensity current;
  final bool customEnabled;
  final VoidCallback onCustom;

  const _LayoutPickerSheet({required this.current, required this.customEnabled, required this.onCustom});

  static Map<LayoutDensity, (IconData, String, String)> _options(AppLocalizations l) => {
    LayoutDensity.auto: (Icons.brightness_auto, l.layoutAuto, l.layoutAutoHint),
    LayoutDensity.compact: (Icons.smartphone, l.layoutCompact, l.layoutCompactHint),
    LayoutDensity.full: (Icons.tablet, l.layoutFull, l.layoutFullHint),
  };

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final primary = Theme.of(context).colorScheme.primary;
    final options = _options(l);
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SheetGrabber(),
          const SizedBox(height: 8),
          for (final entry in options.entries)
            ListTile(
              enabled: !customEnabled,
              leading: Icon(entry.value.$1),
              title: Text(entry.value.$2),
              subtitle: Text(entry.value.$3),
              trailing: !customEnabled && entry.key == current ? Icon(Icons.check, color: primary) : null,
              onTap: () => Navigator.pop(context, entry.key),
            ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.tune),
            title: Text(l.layoutCustom),
            trailing: customEnabled ? Icon(Icons.check, color: primary) : const Icon(Icons.chevron_right),
            onTap: () {
              Navigator.pop(context);
              onCustom();
            },
          ),
        ],
      ),
    );
  }
}

/// Pure black dark mode. Shown on Appearance and mirrored on Battery.
class TrueDarkTile extends StatelessWidget {
  const TrueDarkTile({super.key});

  @override
  Widget build(BuildContext context) => SettingSwitch(
    Settings.trueDark,
    secondary: const Icon(Icons.contrast),
    info: SettingInfoButton(Settings.trueDark),
    enabled: Theme.of(context).brightness == Brightness.dark,
  );
}

/// Keeps the screen awake. Shown on Appearance and mirrored on Battery.
class KeepScreenOnTile extends StatelessWidget {
  const KeepScreenOnTile({super.key});

  @override
  Widget build(BuildContext context) => SettingSwitch(
    Settings.keepScreenOn,
    secondary: const Icon(Icons.screen_lock_portrait),
    info: SettingInfoButton(Settings.keepScreenOn),
  );
}
