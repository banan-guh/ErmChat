import 'dart:async';

import 'package:flutter/material.dart';
import '../../l10n/l10n.dart';
import '../../models/emote_fetch_tier.dart';
import '../../emotes/emote.dart';
import '../../services/emote_cache_manager.dart';
import '../../services/emote_images.dart';
import '../../services/emote_manager.dart';
import '../../util/settings.dart';
import '../../widgets/dialogs.dart';
import '../../widgets/emote_frame_rate.dart';
import 'settings_page.dart';
import 'setting_info.dart';
import 'settings_search.dart';
import '../../widgets/design_tokens.dart';

/// Every provider the visibility toggles cover, in display order.
const _providers = [
  EmoteType.twitch,
  EmoteType.bttv,
  EmoteType.ffz,
  EmoteType.sevenTv,
];

const _providerLabels = {
  EmoteType.twitch: 'Twitch',
  EmoteType.bttv: 'BetterTTV',
  EmoteType.ffz: 'FrankerFaceZ',
  EmoteType.sevenTv: '7TV',
};

class EmotesSettingsScreen extends StatefulWidget {
  final ValueChanged<int>? onEmoteTierChanged;
  final ValueChanged<int>? onEmoteCacheMaxChanged;
  final ValueChanged<EmoteFetchAutoMode>? onEmoteAutoModeChanged;

  /// Nuke action (kills all in-memory emote state, then refetches
  /// everything). Null hides the section (tests, standalone previews).
  final VoidCallback? onNukeEmotes;

  /// Live connectivity (true = cellular data) so the tier slider reflects the
  /// effective tier while auto mode is picking. Null falls back to Wi-Fi.
  final ValueNotifier<bool>? mobileNotifier;

  /// Source of the disk-cache stats shown in the footer. Defaults to the
  /// manager's image owner.
  final EmoteImages? images;

  /// The live manager backing the per-provider visibility toggles. The
  /// section is hidden when null (tests, standalone previews).
  final EmoteManager? emoteManager;

  const EmotesSettingsScreen({
    super.key,
    this.onEmoteTierChanged,
    this.onEmoteCacheMaxChanged,
    this.onEmoteAutoModeChanged,
    this.onNukeEmotes,
    this.mobileNotifier,
    this.images,
    this.emoteManager,
  });

  @override
  State<EmotesSettingsScreen> createState() => _EmotesSettingsScreenState();
}

class _EmotesSettingsScreenState extends State<EmotesSettingsScreen> {
  final _providerEnabled = <EmoteType, bool>{};
  bool _allowUnlisted = true;
  bool _allowPersonal = true;

  /// Enabled-provider snapshot from when the screen opened, so closing it
  /// can diff which providers were newly enabled.
  Set<EmoteType>? _enabledAtOpen;

  @override
  void initState() {
    super.initState();
    _loadProviders();
  }

  Future<void> _loadProviders() async {
    final manager = widget.emoteManager;
    if (manager == null) return;
    final enabled = await manager.enabledProviders();
    if (!mounted) return;
    _enabledAtOpen ??= enabled;
    setState(() {
      for (final type in EmoteType.values) {
        _providerEnabled[type] = enabled.contains(type);
      }
      _allowUnlisted = manager.allowUnlisted7tv;
      _allowPersonal = manager.allowPersonal7tv;
    });
  }

  @override
  void dispose() {
    _settleProviderChanges();
    super.dispose();
  }

  /// Leaving settings settles the provider changes: newly disabled ones drop
  /// their emotes, newly enabled ones refetch. Off-on fiddling or no-change
  /// visits do nothing.
  void _settleProviderChanges() {
    final manager = widget.emoteManager;
    final atOpen = _enabledAtOpen;
    if (manager == null || atOpen == null) return;
    final newlyEnabled = {
      for (final entry in _providerEnabled.entries)
        if (entry.value && !atOpen.contains(entry.key)) entry.key,
    };
    final newlyDisabled = {
      for (final entry in _providerEnabled.entries)
        if (!entry.value && atOpen.contains(entry.key)) entry.key,
    };
    if (newlyDisabled.isNotEmpty) manager.dropProviders(newlyDisabled);
    if (newlyEnabled.isNotEmpty) {
      unawaited(manager.ensureStashed(newlyEnabled));
    }
  }

  Future<void> _onProviderChanged(EmoteType type, bool enabled) async {
    setState(() => _providerEnabled[type] = enabled);
    await widget.emoteManager?.setProviderEnabled(type, enabled);
  }

  Future<void> _onAllowUnlistedChanged(bool allowed) async {
    setState(() => _allowUnlisted = allowed);
    await widget.emoteManager?.setAllowUnlisted7tv(allowed);
  }

  Future<void> _onAllowPersonalChanged(bool allowed) async {
    setState(() => _allowPersonal = allowed);
    await widget.emoteManager?.setAllowPersonal7tv(allowed);
  }

  @override
  Widget build(BuildContext context) {
    return SettingsPage(
      title: Text(context.l10n.pageEmotes),
      body: ListView(
        children: [
          EmoteQualitySection(
            mobileNotifier: widget.mobileNotifier,
            onTierChanged: widget.onEmoteTierChanged,
            onAutoModeChanged: widget.onEmoteAutoModeChanged,
          ),
          EmoteCacheSection(
            images: widget.images ?? widget.emoteManager?.images,
            onCacheMaxChanged: widget.onEmoteCacheMaxChanged,
            onNuke: widget.onNukeEmotes,
          ),
          const EmoteAnimationSection(),
          ...[
            SettingAnchor(
              Settings.emoteProvidersDisabled,
              child: SettingsNavTile(
                key: const Key('providers_tile'),
                icon: Icons.extension,
                title: Settings.emoteProvidersDisabled.titleOf(context.l10n),
                subtitle: _providersSummary(),
                enabled: widget.emoteManager != null,
                onTap: _showProviderSheet,
              ),
            ),
            SettingAnchor(
              Settings.emoteAllowUnlisted7tv,
              child: SwitchListTile(
                key: const Key('allow_unlisted_tile'),
                secondary: const Icon(Icons.visibility_off_outlined),
                title: Text(
                  Settings.emoteAllowUnlisted7tv.titleOf(context.l10n),
                ),
                value: _allowUnlisted,
                onChanged: widget.emoteManager == null
                    ? null
                    : _onAllowUnlistedChanged,
              ),
            ),
            SettingAnchor(
              Settings.emoteAllowPersonal7tv,
              child: SwitchListTile(
                secondary: const Icon(Icons.person_outline),
                title: Text(
                  Settings.emoteAllowPersonal7tv.titleOf(context.l10n),
                ),
                value: _allowPersonal,
                onChanged: widget.emoteManager == null
                    ? null
                    : _onAllowPersonalChanged,
              ),
            ),
          ],
          SizedBox(height: 16),
        ],
      ),
    );
  }

  String _providersSummary() {
    final enabled = [
      for (final type in _providers)
        if (_providerEnabled[type] ?? true) _providerLabels[type]!,
    ];
    return enabled.isEmpty
        ? context.l10n.providersAllDisabled
        : context.l10n.providersEnabled(enabled.join(', '));
  }

  /// Bottom-sheet picker for emote providers: a switch per provider, with
  /// FFZ effects and BTTV modifiers as checkboxes under it while it is on.
  Future<void> _showProviderSheet() {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: _ProviderSheetBody(
          enabled: Map.of(_providerEnabled),
          onProviderChanged: _onProviderChanged,
        ),
      ),
    );
  }
}

/// The provider sheet's contents. It edits its own copy of the enabled flags
/// (so the sheet never races the screen's state) and reports each change out
/// through [onProviderChanged].
class _ProviderSheetBody extends StatefulWidget {
  const _ProviderSheetBody({
    required this.enabled,
    required this.onProviderChanged,
  });

  /// Snapshot of the screen's provider flags when the sheet opened.
  final Map<EmoteType, bool> enabled;
  final void Function(EmoteType type, bool enabled) onProviderChanged;

  @override
  State<_ProviderSheetBody> createState() => _ProviderSheetBodyState();
}

class _ProviderSheetBodyState extends State<_ProviderSheetBody> {
  /// The sheet's own copy: toggles show here first, then land on the manager.
  late final Map<EmoteType, bool> _enabled = Map.of(widget.enabled);

  @override
  Widget build(BuildContext context) {
    return ListView(
      shrinkWrap: true,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              context.l10n.providersTitle,
              style: Theme.of(
                context,
              ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
            ),
          ),
        ),
        for (final type in _providers) ...[
          if (type == EmoteType.sevenTv)
            ..._sevenTvGroup()
          else
            SwitchListTile(
              key: Key('provider_toggle_${type.name}'),
              title: Text(_providerLabels[type] ?? type.name),
              value: _enabled[type] ?? true,
              onChanged: (v) {
                setState(() => _enabled[type] = v);
                widget.onProviderChanged(type, v);
              },
            ),
          if (type == EmoteType.ffz && (_enabled[type] ?? true))
            _prefCheckbox(context.l10n.ffzEffects, Settings.ffzEffects),
          if (type == EmoteType.bttv && (_enabled[type] ?? true))
            _prefCheckbox(context.l10n.bttvModifiers, Settings.bttvModifiers),
        ],
        const SizedBox(height: 8),
      ],
    );
  }

  /// 7TV as one switch over its emotes and its cosmetics (paints and
  /// badges). The parent is on while either is.
  List<Widget> _sevenTvGroup() {
    const type = EmoteType.sevenTv;
    final emotes = _enabled[type] ?? true;
    void setEmotes(bool on) {
      setState(() => _enabled[type] = on);
      widget.onProviderChanged(type, on);
    }

    return [
      ValueListenableBuilder<bool>(
        valueListenable: Settings.sevenTvCosmetics,
        builder: (context, cosmetics, _) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SwitchListTile(
              key: Key('provider_toggle_${type.name}'),
              title: Text(_providerLabels[type]!),
              value: emotes || cosmetics,
              onChanged: (v) {
                setEmotes(v);
                unawaited(Settings.sevenTvCosmetics.set(v));
              },
            ),
            if (emotes || cosmetics) ...[
              _subCheckbox(context.l10n.sevenTvEmotes, emotes, setEmotes),
              _prefCheckbox(
                context.l10n.sevenTvCosmetics,
                Settings.sevenTvCosmetics,
              ),
            ],
          ],
        ),
      ),
    ];
  }

  Widget _prefCheckbox(String title, Pref<bool> pref) =>
      ValueListenableBuilder<bool>(
        valueListenable: pref,
        builder: (context, value, _) => _subCheckbox(title, value, (v) {
          unawaited(pref.set(v));
        }),
      );

  Widget _subCheckbox(String title, bool value, ValueChanged<bool> onChanged) =>
      CheckboxListTile(
        contentPadding: const EdgeInsets.only(left: 40, right: 34),
        dense: true,
        visualDensity: VisualDensity.compact,
        title: Text(title),
        value: value,
        onChanged: (v) => onChanged(v ?? value),
      );
}

/// The emote level slider and auto data saver picker. Shown on Emotes and
/// mirrored on Data.
class EmoteQualitySection extends StatefulWidget {
  const EmoteQualitySection({
    super.key,
    this.mobileNotifier,
    this.onTierChanged,
    this.onAutoModeChanged,
  });

  /// Live connectivity (true = cellular data) so the slider reflects the
  /// effective tier while auto mode is picking. Null falls back to Wi-Fi.
  final ValueNotifier<bool>? mobileNotifier;
  final ValueChanged<int>? onTierChanged;
  final ValueChanged<EmoteFetchAutoMode>? onAutoModeChanged;

  @override
  State<EmoteQualitySection> createState() => _EmoteQualitySectionState();
}

class _EmoteQualitySectionState extends State<EmoteQualitySection> {
  /// Tier picked while dragging, before the release writes it.
  int? _draggingTier;

  /// Off until the user changes auto mode or connectivity, so the stored
  /// value arriving at startup lands without a slide.
  bool _animateTier = false;

  int get _tier => _draggingTier ?? Settings.emoteFetchTier.value;

  EmoteFetchAutoMode get _autoMode {
    final index = Settings.emoteFetchAuto.value;
    return index >= 0 && index < EmoteFetchAutoMode.values.length
        ? EmoteFetchAutoMode.values[index]
        : defaultEmoteFetchAutoMode;
  }

  @override
  void initState() {
    super.initState();
    widget.mobileNotifier?.addListener(_animateOnConnectivityChange);
  }

  @override
  void dispose() {
    widget.mobileNotifier?.removeListener(_animateOnConnectivityChange);
    super.dispose();
  }

  void _animateOnConnectivityChange() => _animateTier = true;

  /// Drag feedback only: moves the label/thumb without persisting or
  /// refetching (the tier change itself fires on release).
  void _onTierDragging(double value) {
    if (mounted) setState(() => _draggingTier = value.toInt());
  }

  Future<void> _onTierChanged(double value) async {
    final v = value.toInt();
    await Settings.emoteFetchTier.set(v);
    if (mounted) setState(() => _draggingTier = null);
    widget.onTierChanged?.call(v);
  }

  Future<void> _onAutoModeChanged(EmoteFetchAutoMode mode) async {
    _animateTier = true;
    await Settings.emoteFetchAuto.set(mode.index);
    widget.onAutoModeChanged?.call(mode);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        Settings.emoteFetchTier,
        Settings.emoteFetchAuto,
      ]),
      builder: (context, _) {
        final mobile = widget.mobileNotifier;
        if (mobile == null) return _build(context, isMobile: false);
        return ValueListenableBuilder<bool>(
          valueListenable: mobile,
          builder: (context, isMobile, _) =>
              _build(context, isMobile: isMobile),
        );
      },
    );
  }

  Widget _build(BuildContext context, {required bool isMobile}) {
    final tier = EmoteFetchTier.values[_tier];
    final autoOn = _autoMode != EmoteFetchAutoMode.off;
    final displayTier = autoOn
        ? effectiveEmoteFetchTier(
            manual: tier,
            auto: _autoMode,
            isMobile: isMobile,
          )
        : tier;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _TierSliderRow(
          tier: tier,
          displayTier: displayTier,
          autoOn: autoOn,
          isMobile: isMobile,
          animate: _animateTier,
          onDragging: _onTierDragging,
          onChangeEnd: _onTierChanged,
        ),
        _AutoModePicker(mode: _autoMode, onChanged: _onAutoModeChanged),
      ],
    );
  }
}

/// The tier slider block: its header, the picked tier above the thumb, the
/// slider itself and the note under it (auto mode's effective tier, or the
/// hint for the manual one).
class _TierSliderRow extends StatelessWidget {
  const _TierSliderRow({
    required this.tier,
    required this.displayTier,
    required this.autoOn,
    required this.isMobile,
    required this.animate,
    required this.onDragging,
    required this.onChangeEnd,
  });

  /// Tier picked by hand, which the hint under the slider describes.
  final EmoteFetchTier tier;

  /// Tier the slider shows: auto mode's effective pick while it is on.
  final EmoteFetchTier displayTier;

  /// True while auto mode picks the tier, which locks the slider.
  final bool autoOn;
  final bool isMobile;

  /// Whether the thumb slides to a new tier instead of jumping to it.
  final bool animate;

  /// Drag feedback only; the change itself is written on release.
  final ValueChanged<double> onDragging;
  final ValueChanged<double> onChangeEnd;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingAnchor(
          Settings.emoteFetchTier,
          child: SettingsSectionHeader(
            Settings.emoteFetchTier.titleOf(context.l10n),
            trailing: SettingInfoButton(Settings.emoteFetchTier),
          ),
        ),
        TweenAnimationBuilder<double>(
          duration: animate ? Motion.slow : Duration.zero,
          curve: Motion.move,
          tween: Tween<double>(end: displayTier.index.toDouble()),
          builder: (context, animatedValue, _) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: AnimatedSwitcher(
                    duration: Motion.normal,
                    child: Text(
                      _tierLabel(context.l10n, displayTier),
                      key: ValueKey('tier_label_${displayTier.label}'),
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                ),
                Slider(
                  key: const Key('emote_tier_slider'),
                  value: autoOn ? animatedValue : displayTier.index.toDouble(),
                  min: 0,
                  max: (EmoteFetchTier.values.length - 1).toDouble(),
                  divisions: EmoteFetchTier.values.length - 1,
                  label: _tierLabel(context.l10n, displayTier),
                  onChanged: autoOn ? null : onDragging,
                  onChangeEnd: autoOn ? null : onChangeEnd,
                ),
              ],
            );
          },
        ),
        SizedBox(
          height: 48,
          width: double.infinity,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Align(
              alignment: Alignment.centerLeft,
              child: AnimatedSwitcher(
                duration: Motion.normal,
                child: autoOn
                    ? Text(
                        isMobile
                            ? context.l10n.autoTierCellular(
                                _tierLabel(context.l10n, displayTier),
                              )
                            : context.l10n.autoTierWifi(
                                _tierLabel(context.l10n, displayTier),
                              ),
                        key: ValueKey(
                          'auto_note_${isMobile}_${displayTier.label}',
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      )
                    : Text(
                        _tierHint(context.l10n, tier),
                        key: ValueKey('tier_subtitle_${tier.label}'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// The auto data saver block: its header, the mode picker and the hint
/// describing the selected mode.
class _AutoModePicker extends StatelessWidget {
  const _AutoModePicker({required this.mode, required this.onChanged});

  final EmoteFetchAutoMode mode;
  final ValueChanged<EmoteFetchAutoMode> onChanged;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingAnchor(
          Settings.emoteFetchAuto,
          child: SettingsSectionHeader(
            Settings.emoteFetchAuto.titleOf(context.l10n),
            trailing: SettingInfoButton(Settings.emoteFetchAuto),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: SegmentedButton<EmoteFetchAutoMode>(
            key: const Key('emote_auto_mode'),
            segments: [
              for (final option in EmoteFetchAutoMode.values)
                ButtonSegment(
                  value: option,
                  // Narrow phones shrink the word instead of breaking it.
                  label: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      _autoModeLabel(context.l10n, option),
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ),
            ],
            selected: {mode},
            showSelectedIcon: false,
            onSelectionChanged: (selection) => onChanged(selection.first),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Text(
            _autoModeHint(context.l10n, mode),
            style: Theme.of(context).textTheme.bodyMedium,
          ),
        ),
      ],
    );
  }
}

String _tierLabel(AppLocalizations l, EmoteFetchTier t) => switch (t) {
  EmoteFetchTier.nothing => l.tierNothing,
  EmoteFetchTier.low => l.tierLow,
  EmoteFetchTier.medium => l.tierMedium,
  EmoteFetchTier.high => l.tierHigh,
};

String _tierHint(AppLocalizations l, EmoteFetchTier t) => switch (t) {
  EmoteFetchTier.nothing => l.tierNothingHint,
  EmoteFetchTier.low => l.tierLowHint,
  EmoteFetchTier.medium => l.tierMediumHint,
  EmoteFetchTier.high => l.tierHighHint,
};

String _autoModeLabel(AppLocalizations l, EmoteFetchAutoMode m) => switch (m) {
  EmoteFetchAutoMode.off => l.autoModeOff,
  EmoteFetchAutoMode.balanced => l.autoModeBalanced,
  EmoteFetchAutoMode.aggressive => l.autoModeAggressive,
};

String _autoModeHint(AppLocalizations l, EmoteFetchAutoMode m) => switch (m) {
  EmoteFetchAutoMode.off => l.autoModeOffHint,
  EmoteFetchAutoMode.balanced => l.autoModeBalancedHint,
  EmoteFetchAutoMode.aggressive => l.autoModeAggressiveHint,
};

/// The emote disk cache cap, apply and clear buttons, and usage footer.
/// Shown on Emotes and mirrored on Data.
class EmoteCacheSection extends StatefulWidget {
  const EmoteCacheSection({
    super.key,
    this.images,
    this.onCacheMaxChanged,
    this.onNuke,
  });

  /// Source of the disk-cache stats shown in the footer.
  final EmoteImages? images;
  final ValueChanged<int>? onCacheMaxChanged;

  /// Kills all in-memory emote state, then refetches everything.
  final VoidCallback? onNuke;

  @override
  State<EmoteCacheSection> createState() => _EmoteCacheSectionState();
}

class _EmoteCacheSectionState extends State<EmoteCacheSection> {
  /// Cap picked on the slider, before Apply writes it.
  int? _draftCacheMb;
  EmoteCacheStats? _stats;

  int get _appliedCacheMb => Settings.emoteCacheMb.value;

  int get _draftCache => _draftCacheMb ?? _appliedCacheMb;

  @override
  void initState() {
    super.initState();
    _loadStats();
  }

  Future<void> _loadStats() async {
    final images = widget.images;
    if (images == null) return;
    final stats = await images.stats();
    if (mounted) setState(() => _stats = stats);
  }

  Future<void> _applyCacheMb() async {
    // The slider can move while this awaits; apply one value throughout.
    final target = _draftCache;
    await Settings.emoteCacheMb.set(target);
    widget.onCacheMaxChanged?.call(target);
    // Evict now so the footer reflects the new cap immediately, not just on
    // the next emote fetch.
    final images = widget.images;
    if (images != null) {
      images.cacheCapMb = target;
      await images.enforceCache();
    }
    if (!mounted) return;
    setState(() => _draftCacheMb = target);
    _loadStats();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Settings.emoteCacheMb,
      builder: (context, _) {
        final draft = _draftCache;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SettingAnchor(
              Settings.emoteCacheMb,
              child: SettingsSectionHeader(
                Settings.emoteCacheMb.titleOf(context.l10n),
                trailing: SettingInfoButton(Settings.emoteCacheMb),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Text(
                context.l10n.emoteCacheEstimate(
                  draft,
                  estimatedEmoteCount(
                    capBytes: draft * bytesPerMb,
                    fileCount: _stats?.fileCount ?? 0,
                    totalBytes: _stats?.totalBytes ?? 0,
                  ),
                ),
              ),
            ),
            Slider(
              key: const Key('emote_cache_slider'),
              value: draft.toDouble(),
              min: minEmoteCacheMb.toDouble(),
              max: maxEmoteCacheMb.toDouble(),
              divisions: 30,
              label: '$draft MB',
              onChanged: (value) =>
                  setState(() => _draftCacheMb = value.toInt()),
            ),
            if (draft == 0)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                child: Text(
                  context.l10n.emoteCacheZeroWarning,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: SettingsActionRow(
                actions: [
                  SettingsAction(
                    context.l10n.apply,
                    FilledButton(
                      key: const Key('emote_cache_apply'),
                      onPressed: draft != _appliedCacheMb
                          ? _applyCacheMb
                          : null,
                      child: Text(context.l10n.apply),
                    ),
                  ),
                  SettingsAction(
                    context.l10n.nukeEmotes,
                    FilledButton(
                      key: const Key('emote_nuke'),
                      onPressed: () async {
                        final confirm = await confirmDialog(
                          context,
                          title: context.l10n.clearEmoteCacheTitle,
                          message: context.l10n.clearEmoteCacheMessage,
                          confirmLabel: context.l10n.clearEmoteCacheConfirm,
                          destructive: true,
                        );
                        if (confirm) widget.onNuke?.call();
                      },
                      child: Text(context.l10n.nukeEmotes),
                    ),
                  ),
                ],
              ),
            ),
            _buildCacheFooter(context),
          ],
        );
      },
    );
  }

  Widget _buildCacheFooter(BuildContext context) {
    final textStyle = Theme.of(context).textTheme.bodySmall?.copyWith(
      color: Theme.of(context).colorScheme.onSurfaceVariant,
    );
    final stats = _stats;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        key: const Key('emote_cache_footer'),
        children: [
          Icon(
            Icons.storage,
            size: 16,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              stats == null
                  ? context.l10n.emoteCacheLoading
                  : context.l10n.emoteCacheStats(
                      stats.fileCount,
                      _formatBytes(stats.totalBytes),
                      _appliedCacheMb,
                    ),
              style: textStyle,
            ),
          ),
        ],
      ),
    );
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

/// Emote animation and the idle frame-rate controls. Shown on Emotes and
/// mirrored on Battery.
class EmoteAnimationSection extends StatefulWidget {
  const EmoteAnimationSection({super.key});

  @override
  State<EmoteAnimationSection> createState() => _EmoteAnimationSectionState();
}

class _EmoteAnimationSectionState extends State<EmoteAnimationSection> {
  /// Frame rate picked while dragging, before the release writes it.
  int? _draggingIdleFps;

  bool get _animateGifs => Settings.animateGifs.value;

  bool get _adaptiveFps => Settings.adaptiveEmoteFps.value;

  int get _idleFps => _draggingIdleFps ?? Settings.idleEmoteFps.value;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        Settings.animateGifs,
        Settings.adaptiveEmoteFps,
        Settings.idleEmoteFps,
        Settings.freezePaintsIdle,
      ]),
      builder: (context, _) {
        final idleEnabled = _animateGifs && _adaptiveFps;
        final idleFps = _idleFps;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SettingsSectionHeader(context.l10n.sectionAnimation),
            SettingAnchor(
              Settings.animateGifs,
              child: SwitchListTile(
                secondary: const Icon(Icons.gif_box),
                title: TitleWithInfo(
                  Settings.animateGifs.titleOf(context.l10n),
                  Settings.animateGifs,
                ),
                value: _animateGifs,
                onChanged: (value) => Settings.animateGifs.set(value),
              ),
            ),
            SettingAnchor(
              Settings.adaptiveEmoteFps,
              child: SwitchListTile(
                secondary: const Icon(Icons.battery_saver_outlined),
                title: TitleWithInfo(
                  Settings.adaptiveEmoteFps.titleOf(context.l10n),
                  Settings.adaptiveEmoteFps,
                ),
                subtitle: Text(context.l10n.adaptiveFpsHint),
                value: _adaptiveFps,
                onChanged: _animateGifs
                    ? (value) => Settings.adaptiveEmoteFps.set(value)
                    : null,
              ),
            ),
            SettingAnchor(
              Settings.idleEmoteFps,
              // The value rides in the caption, so the slider keeps the full
              // width, matching the other slider rows.
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: TextWithTrailing(
                      '${Settings.idleEmoteFps.titleOf(context.l10n)}: '
                      '${_idleFpsLabel(context.l10n, idleFps)}',
                      trailing: SettingInfoButton(Settings.idleEmoteFps),
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: idleEnabled
                            ? null
                            : Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  Slider(
                    key: const Key('idle_emote_fps_slider'),
                    value: idleFps.toDouble(),
                    min: 0,
                    max: kActiveEmoteFps.toDouble(),
                    divisions: kActiveEmoteFps ~/ 5,
                    label: _idleFpsLabel(context.l10n, idleFps),
                    onChanged: idleEnabled
                        ? (value) =>
                              setState(() => _draggingIdleFps = value.round())
                        : null,
                    onChangeEnd: (value) async {
                      await Settings.idleEmoteFps.set(value.round());
                      if (mounted) setState(() => _draggingIdleFps = null);
                    },
                  ),
                ],
              ),
            ),
            SettingAnchor(
              Settings.freezePaintsIdle,
              child: SwitchListTile(
                secondary: const Icon(Icons.motion_photos_pause_outlined),
                title: Text(Settings.freezePaintsIdle.titleOf(context.l10n)),
                value: Settings.freezePaintsIdle.value,
                onChanged: _animateGifs
                    ? (value) => Settings.freezePaintsIdle.set(value)
                    : null,
              ),
            ),
          ],
        );
      },
    );
  }

  static String _idleFpsLabel(AppLocalizations l, int fps) =>
      fps == 0 ? l.idleFpsFreeze : l.fpsValue(fps);
}
