import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../util/prefs.dart';
import '../../util/settings.dart';
import 'settings_page.dart';
import 'settings_search.dart';

/// Settings rows bound directly to one stored value.
///
/// A change writes through to its [Settings] entry, which notifies the
/// widgets that read it, then optionally forwards to [onChanged] for callers
/// that need an inline action.

/// One flag's switch row, anchored so search can jump to it. The setting is
/// both the value and the label, so the row adds nothing of its own.
class SettingSwitch extends StatelessWidget {
  const SettingSwitch(
    this.setting, {
    super.key,
    this.subtitle,
    this.secondary,
    this.info,
    this.enabled = true,
    this.onChanged,
  });

  final Setting<bool> setting;
  final String? subtitle;
  final Widget? secondary;

  /// Sits right after the title text, such as an info button.
  final Widget? info;
  final bool enabled;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => SettingAnchor(
    setting,
    child: PrefsSwitchTile(
      title: setting.titleOf(context.l10n),
      subtitle: subtitle,
      secondary: secondary,
      info: info,
      pref: setting,
      enabled: enabled,
      onChanged: onChanged,
    ),
  );
}

/// Switch row for one [Settings] flag. It shows the live value, so a write
/// from anywhere else moves it too.
class PrefsSwitchTile extends StatelessWidget {
  const PrefsSwitchTile({
    super.key,
    required this.title,
    this.subtitle,
    this.secondary,
    this.titleTrailing,
    this.info,
    required this.pref,
    this.onChanged,
    this.enabled = true,
  });

  final String title;
  final String? subtitle;
  final Widget? secondary;

  /// Sits at the end of the title row, before the switch.
  final Widget? titleTrailing;

  /// Sits right after the title text, such as an info button.
  final Widget? info;
  final Pref<bool> pref;
  final ValueChanged<bool>? onChanged;
  final bool enabled;

  Future<void> _onChanged(bool value) async {
    await pref.set(value);
    onChanged?.call(value);
  }

  @override
  Widget build(BuildContext context) {
    final trailing = titleTrailing;
    final subtitle = this.subtitle;
    final title = TextWithTrailing(this.title, trailing: info);
    return ValueListenableBuilder(
      valueListenable: pref,
      builder: (context, value, _) => SwitchListTile(
        secondary: secondary,
        // With a title trailing, the subtitle joins the title slot so the
        // trailing centers on both lines, not on the title alone.
        title: trailing == null
            ? title
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        title,
                        if (subtitle != null)
                          Text(subtitle, style: _subtitleStyle(context)),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  trailing,
                ],
              ),
        subtitle: subtitle == null || trailing != null ? null : Text(subtitle),
        value: value,
        onChanged: enabled ? _onChanged : null,
      ),
    );
  }

  /// The list tile's own subtitle look, dimmed when disabled.
  TextStyle? _subtitleStyle(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return theme.textTheme.bodyMedium?.copyWith(
      color: enabled
          ? scheme.onSurfaceVariant
          : scheme.onSurface.withValues(alpha: 0.38),
    );
  }
}

/// Nav row for one [Settings] entry: the anchor and title come from it, so the
/// row only picks an icon and what the tap does.
class SettingNavTile extends StatelessWidget {
  SettingNavTile(
    Setting<Object?> setting, {
    super.key,
    required this.icon,
    this.subtitle,
    this.enabled = true,
    this.titleTrailing,
    required this.onTap,
  }) : _titleOf = setting.titleOf,
       _anchor = ((child) => SettingAnchor(setting, child: child));

  /// The same row for a [SettingsRow], which stores nothing.
  SettingNavTile.row(
    SettingsRow row, {
    super.key,
    required this.icon,
    this.subtitle,
    this.enabled = true,
    this.titleTrailing,
    required this.onTap,
  }) : _titleOf = row.titleOf,
       _anchor = ((child) => SettingAnchor.row(row, child: child));

  final IconData icon;
  final String? subtitle;
  final bool enabled;

  /// Sits at the end of the title row.
  final Widget? titleTrailing;
  final VoidCallback onTap;
  final String Function(AppLocalizations) _titleOf;
  final Widget Function(Widget) _anchor;

  @override
  Widget build(BuildContext context) => _anchor(
    SettingsNavTile(
      icon: icon,
      title: _titleOf(context.l10n),
      subtitle: subtitle,
      enabled: enabled,
      titleTrailing: titleTrailing,
      onTap: onTap,
    ),
  );
}

/// Slider settings row. Keeps a local drag value and persists on release,
/// matching the app's existing slider behavior.
class PrefsSliderTile extends StatefulWidget {
  const PrefsSliderTile({
    super.key,
    required this.label,
    this.sliderLabel,
    required this.min,
    required this.max,
    this.divisions,
    required this.defaultValue,
    required this.read,
    required this.write,
    this.onChanged,
    this.enabled = true,
    this.labelTrailing,
    this.tint,
    this.showSliderLabel = true,
  });

  /// Colors the caption and track for a value, such as a warning red.
  final Color? Function(double value)? tint;

  /// Renders the caption from the current slider value.
  final String Function(double value) label;

  /// Renders the drag tooltip; defaults to [label].
  final String Function(double value)? sliderLabel;

  /// Whether the drag tooltip shows. Off for sliders whose caption already
  /// carries the full value.
  final bool showSliderLabel;
  final double min;
  final double max;
  final int? divisions;
  final double defaultValue;
  final double Function() read;
  final Future<void> Function(double value) write;
  final ValueChanged<double>? onChanged;

  /// When false, the slider is inert and the caption is dimmed.
  final bool enabled;

  /// Sits right after the caption, such as an info button.
  final Widget? labelTrailing;

  @override
  State<PrefsSliderTile> createState() => _PrefsSliderTileState();
}

class _PrefsSliderTileState extends State<PrefsSliderTile> {
  double? _value;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await Prefs.load();
    if (!mounted) return;
    setState(() => _value = widget.read());
  }

  @override
  Widget build(BuildContext context) {
    final value = _value ?? widget.defaultValue;
    final enabled = widget.enabled;
    final tint = enabled ? widget.tint?.call(value) : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: TextWithTrailing(
            widget.label(value),
            trailing: widget.labelTrailing,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: enabled
                  ? tint
                  : Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        Slider(
          value: value,
          min: widget.min,
          max: widget.max,
          divisions: widget.divisions,
          activeColor: tint,
          label: widget.showSliderLabel
              ? (widget.sliderLabel ?? widget.label)(value)
              : null,
          onChanged: enabled
              ? (v) {
                  setState(() => _value = v);
                  widget.onChanged?.call(v);
                }
              : null,
          onChangeEnd: enabled ? widget.write : null,
        ),
      ],
    );
  }
}
