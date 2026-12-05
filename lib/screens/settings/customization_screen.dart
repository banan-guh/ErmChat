import 'package:flutter/material.dart';
import '../../l10n/l10n.dart';
import '../../theme_colors.dart';
import '../../util/layout_density.dart';
import '../../util/timestamp_formatter.dart';
import '../../widgets/dialogs.dart';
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
    final mode = await showModalBottomSheet<ThemeMode>(
      context: context,
      showDragHandle: false,
      useSafeArea: true,
      builder: (_) => SafeArea(
        top: false,
        bottom: true,
        child: _ThemePickerSheet(current: _themeMode),
      ),
    );
    if (mode == null || !mounted || mode == _themeMode) return;
    await Settings.themeMode.set(mode);
  }

  LayoutDensity get _layoutDensity => Settings.layoutDensity.value;

  Future<void> _pickLayoutDensity(BuildContext context) async {
    final picked = await showModalBottomSheet<LayoutDensity>(
      context: context,
      showDragHandle: false,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => SafeArea(
        top: false,
        bottom: true,
        child: _LayoutPickerSheet(
          current: _layoutDensity,
          customEnabled: _customLayoutEnabled,
          onCustom: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const CustomLayoutScreen()),
          ),
        ),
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
    final now = DateTime.now();
    final selected = await showChoiceDialog<String>(
      context,
      title: context.l10n.timestampFormatTitle,
      value: _timestampFormat,
      height: 420,
      options: [
        for (final fmt in kTimestampFormats)
          (fmt, fmt, context.l10n.timestampExample(formatTimestamp(now, fmt))),
      ],
    );
    if (selected == null || selected == _timestampFormat) return;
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

  /// A row that opens [onTap], titled and anchored by [setting].
  Widget _navTile(
    Setting<Object?> setting,
    IconData icon, {
    String? subtitle,
    bool enabled = true,
    required VoidCallback onTap,
  }) {
    return SettingAnchor(
      setting,
      child: SettingsNavTile(
        icon: icon,
        title: setting.titleOf(context.l10n),
        subtitle: subtitle,
        enabled: enabled,
        onTap: onTap,
      ),
    );
  }

  /// The accent color presets under their own label.
  Widget _accentSection() {
    return SettingAnchor(
      Settings.accentColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Text(
              Settings.accentColor.titleOf(context.l10n),
              style: Theme.of(
                context,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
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
                    selected: entry.key == _accentKey,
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
    return SettingsPage(
      title: Text(context.l10n.pageAppearance),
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
        builder: (context, _) => ListView(
          children: [
            SettingsSectionHeader(context.l10n.sectionTheme),
            _navTile(
              Settings.themeMode,
              Icons.brightness_medium,
              subtitle: switch (_themeMode) {
                ThemeMode.system => context.l10n.themeSystem,
                ThemeMode.light => context.l10n.themeLight,
                ThemeMode.dark => context.l10n.themeDark,
              },
              onTap: () => _pickTheme(context),
            ),
            _accentSection(),
            const TrueDarkTile(),
            SettingsSectionHeader(context.l10n.sectionLayout),
            _navTile(
              Settings.layoutDensity,
              Icons.view_compact,
              subtitle: _customLayoutEnabled
                  ? context.l10n.layoutCustom
                  : switch (_layoutDensity) {
                      LayoutDensity.auto =>
                        isCompactLayout(context)
                            ? context.l10n.layoutAutoCompact
                            : context.l10n.layoutAutoFull,
                      LayoutDensity.compact => context.l10n.layoutCompact,
                      LayoutDensity.full => context.l10n.layoutFull,
                    },
              onTap: () => _pickLayoutDensity(context),
            ),
            SettingAnchor.row(
              SettingsRow.editLayout,
              child: ListTile(
                title: Text(SettingsRow.editLayout.titleOf(context.l10n)),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  widget.onEditLayout?.call();
                  Navigator.of(context).popUntil((r) => r.isFirst);
                },
              ),
            ),
            SettingSwitch(
              Settings.haptics,
              secondary: const Icon(Icons.vibration),
            ),
            SettingsSectionHeader(context.l10n.sectionChatDisplay),
            SettingAnchor(
              Settings.chatFontSize,
              child: PrefsSliderTile(
                label: (v) =>
                    '${Settings.chatFontSize.titleOf(context.l10n)}: ${v.round()}',
                min: 8,
                max: 24,
                divisions: 16,
                defaultValue: 14,
                read: () => Settings.chatFontSize.value,
                write: (v) => Settings.chatFontSize.set(v),
              ),
            ),
            SettingAnchor(
              Settings.chatFontWeight,
              child: SettingsNavTile(
                icon: Icons.format_bold,
                title: Settings.chatFontWeight.titleOf(context.l10n),
                subtitle: switch (_fontWeight) {
                  500 => context.l10n.fontWeightMedium,
                  600 => context.l10n.fontWeightSemibold,
                  700 => context.l10n.fontWeightBold,
                  _ => context.l10n.fontWeightNormal,
                },
                onTap: _pickFontWeight,
              ),
            ),
            SettingSwitch(
              Settings.showTimestamps,
              secondary: const Icon(Icons.schedule),
            ),
            ValueListenableBuilder(
              valueListenable: Settings.showTimestamps,
              builder: (context, show, _) => _navTile(
                Settings.timestampFormat,
                Icons.access_time,
                subtitle: _timestampFormat,
                enabled: show,
                onTap: _pickTimestampFormat,
              ),
            ),
            SettingSwitch(
              Settings.checkeredMessages,
              subtitle: context.l10n.checkeredHint,
            ),
            SettingSwitch(Settings.lineSeparator),
            SettingsSectionHeader(context.l10n.sectionDisplay),
            const KeepScreenOnTile(),
            SettingsSectionHeader(context.l10n.sectionNavigation),
            SettingSwitch(Settings.fastChannelSnap),
            SettingSwitch(Settings.reopenLastChannel),
          ],
        ),
      ),
    );
  }
}

class _AccentSwatch extends StatelessWidget {
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  const _AccentSwatch({
    super.key,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final onColor =
        ThemeData.estimateBrightnessForColor(color) == Brightness.dark
        ? Colors.white
        : Colors.black;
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

/// The grabber both picker sheets draw. [showDragHandle] draws its own with
/// different spacing, so the sheets keep this one.
Widget _sheetDragHandle() {
  return Center(
    child: Container(
      width: 32,
      height: 4,
      decoration: BoxDecoration(
        color: Colors.grey[400],
        borderRadius: BorderRadius.circular(Radii.small),
      ),
    ),
  );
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
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sheetDragHandle(),
          const SizedBox(height: 8),
          for (final entry in _options(context.l10n).entries)
            ListTile(
              leading: Icon(entry.value.$1),
              title: Text(entry.value.$2),
              trailing: entry.key == current
                  ? Icon(
                      Icons.check,
                      color: Theme.of(context).colorScheme.primary,
                    )
                  : null,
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

  const _LayoutPickerSheet({
    required this.current,
    required this.customEnabled,
    required this.onCustom,
  });

  static Map<LayoutDensity, (IconData, String, String)> _options(
    AppLocalizations l,
  ) => {
    LayoutDensity.auto: (Icons.brightness_auto, l.layoutAuto, l.layoutAutoHint),
    LayoutDensity.compact: (
      Icons.smartphone,
      l.layoutCompact,
      l.layoutCompactHint,
    ),
    LayoutDensity.full: (Icons.tablet, l.layoutFull, l.layoutFullHint),
  };

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _sheetDragHandle(),
          const SizedBox(height: 8),
          for (final entry in _options(context.l10n).entries)
            ListTile(
              enabled: !customEnabled,
              leading: Icon(entry.value.$1),
              title: Text(entry.value.$2),
              subtitle: Text(entry.value.$3),
              trailing: !customEnabled && entry.key == current
                  ? Icon(
                      Icons.check,
                      color: Theme.of(context).colorScheme.primary,
                    )
                  : null,
              onTap: () => Navigator.pop(context, entry.key),
            ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.tune),
            title: Text(context.l10n.layoutCustom),
            trailing: customEnabled
                ? Icon(
                    Icons.check,
                    color: Theme.of(context).colorScheme.primary,
                  )
                : const Icon(Icons.chevron_right),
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
