import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../providers/feature_providers.dart';
import '../../services/app_restart.dart';
import '../../services/archive.dart';
import '../../services/recent_messages.dart';
import '../../util/constants.dart';
import '../../widgets/dialogs.dart';
import 'data_usage_screen.dart';
import 'prefs_tiles.dart';
import 'recent_messages_settings_screen.dart';
import 'setting_info.dart';
import 'settings_page.dart';
import 'settings_search.dart';
import '../../widgets/app_snack.dart';
import '../../util/settings.dart';

/// The archive opens at launch, so a change waits for a restart. Tell the
/// user instead of leaving the new setting silently inert.
void _showArchiveRestartPrompt(BuildContext context) {
  showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(ctx.l10n.archiveRestartTitle),
      content: Text(ctx.l10n.archiveRestartNote),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: Text(ctx.l10n.cancel),
        ),
        if (AppRestart.isSupported)
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              AppRestart.restart();
            },
            child: Text(ctx.l10n.restart),
          ),
      ],
    ),
  );
}

/// Where past messages come from and how many load.
class HistorySettingsScreen extends StatelessWidget {
  const HistorySettingsScreen({super.key, this.onRecentMessagesModeChanged});

  final ValueChanged<RecentMessagesConfig>? onRecentMessagesModeChanged;

  @override
  Widget build(BuildContext context) {
    return SettingsPage(
      title: Text(context.l10n.pageHistory),
      body: SettingInfoScope(
        child: ListView(
          children: [
            SettingsPageIntro(context.l10n.historyPageIntro),
            const MaxMessagesTile(),
            RecentMessagesSourceTile(onChanged: onRecentMessagesModeChanged),
            const HistoryFetchTiles(),
            SettingsSectionHeader(context.l10n.sectionArchive),
            SettingSwitch(
              Settings.archiveEnabled,
              subtitle: context.l10n.archiveRestartNote,
              onChanged: (_) => _showArchiveRestartPrompt(context),
            ),
            const ArchiveLimitsTile(),
          ],
        ),
      ),
    );
  }
}

/// Dynamic history fetch, and below it the manual count it replaces while
/// on: greyed then, and a tap offers to turn dynamic fetch off. Dynamic
/// fetch greys out without the archive. Shown on History and mirrored on
/// Data.
class HistoryFetchTiles extends StatefulWidget {
  const HistoryFetchTiles({super.key});

  @override
  State<HistoryFetchTiles> createState() => _HistoryFetchTilesState();
}

class _HistoryFetchTilesState extends State<HistoryFetchTiles> {
  Future<void> _turnOff() async {
    await Settings.historyDynamicFetch.set(false);
  }

  void _blockedSnack() => AppSnack.show(
    context,
    context.l10n.historyLimitDynamic,
    actionLabel: context.l10n.turnOff,
    onAction: _turnOff,
  );

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Column(
      children: [
        ValueListenableBuilder(
          valueListenable: Settings.archiveEnabled,
          builder: (context, archive, _) => NeedsArchive(
            archive: archive,
            child: SettingSwitch(
              Settings.historyDynamicFetch,
              subtitle: l.gapFillSubtitle,
              info: SettingInfoButton(Settings.historyDynamicFetch),
              enabled: archive,
            ),
          ),
        ),
        SettingAnchor(
          Settings.recentMessagesLimit,
          child: ListenableBuilder(
            listenable: Listenable.merge([
              Settings.historyDynamicFetch,
              Settings.archiveEnabled,
            ]),
            builder: (context, _) {
              final dynamicFetch = Settings.dynamicFetchOn;
              final limit = PrefsSliderTile(
                label: (v) =>
                    '${Settings.recentMessagesLimit.titleOf(l)}: ${v.round()}',
                labelTrailing: SettingInfoButton(Settings.recentMessagesLimit),
                sliderLabel: (v) => '${v.round()}',
                min: 0,
                max: 800,
                divisions: 8,
                enabled: !dynamicFetch,
                defaultValue: kRecentMessagesLimitDefault.toDouble(),
                read: () =>
                    Settings.recentMessagesLimit.value.clamp(0, 800).toDouble(),
                write: (v) => Settings.recentMessagesLimit.set(v.round()),
              );
              // One tree either way, so the slider keeps its state.
              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: dynamicFetch ? _blockedSnack : null,
                child: limit,
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Greys [child] while the archive is off; a tap offers to turn it on.
class NeedsArchive extends StatelessWidget {
  const NeedsArchive({super.key, required this.archive, required this.child});

  final bool archive;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    // One tree either way, so [child] keeps its state across the toggle.
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: archive
          ? null
          : () => AppSnack.show(
              context,
              context.l10n.archiveNeeded,
              actionLabel: context.l10n.turnOn,
              onAction: () async {
                await Settings.archiveEnabled.set(true);
                if (context.mounted) _showArchiveRestartPrompt(context);
              },
            ),
      child: child,
    );
  }
}

/// The live buffer's size. Only used without the archive, which reads
/// anything older from disk; greyed while it is on, and a tap offers to
/// turn it off.
class MaxMessagesTile extends StatelessWidget {
  const MaxMessagesTile({super.key});

  static int _stepIndexFor(int value) {
    var best = 0;
    var bestDistance = (value - kMaxMessagesPerChannelValues[0]).abs();
    for (var i = 1; i < kMaxMessagesPerChannelValues.length; i++) {
      final distance = (value - kMaxMessagesPerChannelValues[i]).abs();
      if (distance < bestDistance) {
        best = i;
        bestDistance = distance;
      }
    }
    return best;
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return SettingAnchor(
      Settings.maxMessagesPerChannel,
      child: ValueListenableBuilder(
        valueListenable: Settings.archiveEnabled,
        builder: (context, archive, _) {
          final slider = PrefsSliderTile(
            enabled: !archive,
            label: (v) =>
                '${Settings.maxMessagesPerChannel.titleOf(l)}: '
                '${kMaxMessagesPerChannelValues[v.round()]}',
            sliderLabel: (v) => '${kMaxMessagesPerChannelValues[v.round()]}',
            min: 0,
            max: (kMaxMessagesPerChannelValues.length - 1).toDouble(),
            divisions: kMaxMessagesPerChannelValues.length - 1,
            defaultValue: _stepIndexFor(
              kMaxMessagesPerChannelDefault,
            ).toDouble(),
            read: () =>
                _stepIndexFor(Settings.maxMessagesPerChannel.value).toDouble(),
            write: (v) => Settings.maxMessagesPerChannel.set(
              kMaxMessagesPerChannelValues[v.round()],
            ),
          );
          // One tree either way, so the slider keeps its state.
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: !archive
                ? null
                : () => AppSnack.show(
                    context,
                    l.archiveSetsBuffer,
                    actionLabel: l.turnOff,
                    onAction: () async {
                      await Settings.archiveEnabled.set(false);
                      if (context.mounted) _showArchiveRestartPrompt(context);
                    },
                  ),
            child: slider,
          );
        },
      ),
    );
  }
}

/// Opens the history provider picker.
class RecentMessagesSourceTile extends StatelessWidget {
  const RecentMessagesSourceTile({super.key, this.onChanged});

  final ValueChanged<RecentMessagesConfig>? onChanged;

  @override
  Widget build(BuildContext context) => SettingAnchor(
    Settings.recentMessagesMode,
    child: SettingsNavTile(
      icon: Icons.history,
      title: Settings.recentMessagesMode.titleOf(context.l10n),
      titleTrailing: SettingInfoButton(Settings.recentMessagesMode),
      subtitle: context.l10n.chooseProvider,
      onTap: () => Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => RecentMessagesSettingsScreen(onChanged: onChanged),
        ),
      ),
    ),
  );
}

/// How long and how much chat the archive keeps, with its size on disk.
/// Apply saves the sliders; tightening a limit asks first, since older chat
/// is deleted at once. Abandon deletes the whole archive.
class ArchiveLimitsTile extends ConsumerStatefulWidget {
  const ArchiveLimitsTile({super.key});

  /// The retention choices, in days.
  static const days = [1, 3, 7, 14, 30];

  /// The per-channel choices, in MB. 0 is no cap, so it comes last.
  static const megabytes = [10, 25, 50, 100, 250, 0];

  @override
  ConsumerState<ArchiveLimitsTile> createState() => _ArchiveLimitsTileState();
}

class _ArchiveLimitsTileState extends ConsumerState<ArchiveLimitsTile> {
  static const _days = ArchiveLimitsTile.days;
  static const _mb = ArchiveLimitsTile.megabytes;
  final _index = [_days.length - 1, _mb.length - 1];
  int? _sizeBytes;
  int? _keptBytes;

  List<int> get _saved => [
    _snap(_days, Settings.archiveRetentionDays.value),
    _snap(_mb, Settings.archiveChannelCapMb.value),
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// The largest choice at or below [value], so a stored value off the list
  /// snaps down. 0 (no cap) ranks above every size.
  static int _snap(List<int> choices, int value) {
    int rank(int v) => v == 0 ? 1 << 30 : v;
    var index = 0;
    for (var i = 0; i < choices.length; i++) {
      if (rank(choices[i]) <= rank(value)) index = i;
    }
    return index;
  }

  Future<void> _load() async {
    await Settings.bind();
    if (!mounted) return;
    setState(() {
      _index[0] = _snap(_days, Settings.archiveRetentionDays.value);
      _index[1] = _snap(_mb, Settings.archiveChannelCapMb.value);
    });
    await _readSizes();
  }

  Future<void> _readSizes() async {
    final size = await Archive.defaultSizeBytes();
    final kept = await ref.read(archiveProvider)?.keptBytes();
    if (!mounted) return;
    setState(() {
      _sizeBytes = size;
      _keptBytes = kept;
    });
  }

  String _label(AppLocalizations l, int slider, int index) => slider == 0
      ? l.archiveDays(_days[index])
      : _mb[index] == 0
      ? l.archiveNoCap
      : l.archiveMegabytes(_mb[index]);

  Future<void> _apply() async {
    await _commit(0, _index[0]);
    await _commit(1, _index[1]);
  }

  Future<void> _abandon() async {
    final l = context.l10n;
    final ok = await confirmDialog(
      context,
      title: l.archiveAbandonTitle,
      message: l.archiveAbandonMessage,
      confirmLabel: l.archiveAbandonConfirm,
      destructive: true,
    );
    if (!ok) return;
    final archive = ref.read(archiveProvider);
    await (archive == null ? Archive.deleteDefault() : archive.wipe());
    await _readSizes();
  }

  Future<void> _commit(int slider, int index) async {
    final saved = _saved[slider];
    if (index == saved) return;
    final l = context.l10n;
    if (index < saved) {
      final value = _label(l, slider, index);
      final ok = await confirmDialog(
        context,
        title: l.archiveShortenTitle,
        message: slider == 0
            ? l.archiveShortenMessage(value)
            : l.archiveCapMessage(value),
        confirmLabel: l.archiveShortenConfirm,
        destructive: true,
      );
      if (!ok) {
        if (mounted) setState(() => _index[slider] = saved);
        return;
      }
    }
    final archive = ref.read(archiveProvider);
    if (slider == 0) {
      await Settings.archiveRetentionDays.set(_days[index]);
      await archive?.setRetention(Duration(days: _days[index]));
    } else {
      await Settings.archiveChannelCapMb.set(_mb[index]);
      await archive?.setChannelCap(Archive.capBytes(_mb[index]));
    }
    if (!mounted) return;
    setState(() {});
    await _readSizes();
  }

  Widget _slider(
    BuildContext context,
    Setting<Object?> setting,
    int slider,
    int choices, {
    required bool enabled,
  }) {
    final l = context.l10n;
    final label = _label(l, slider, _index[slider]);
    return SettingAnchor(
      setting,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: TextWithTrailing(
              '${setting.titleOf(l)}: $label',
              trailing: SettingInfoButton(setting),
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: enabled
                    ? null
                    : Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Slider(
            value: _index[slider].toDouble(),
            max: (choices - 1).toDouble(),
            divisions: choices - 1,
            label: label,
            onChanged: enabled
                ? (v) => setState(() => _index[slider] = v.round())
                : null,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final size = _sizeBytes;
    final kept = _keptBytes ?? 0;
    final note = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return ListenableBuilder(
      listenable: Listenable.merge([
        Settings.archiveEnabled,
        Settings.archiveRetentionDays,
        Settings.archiveChannelCapMb,
      ]),
      builder: (context, _) {
        final archive = Settings.archiveEnabled.value;
        return NeedsArchive(
          archive: archive,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _slider(
                context,
                Settings.archiveRetentionDays,
                0,
                _days.length,
                enabled: archive,
              ),
              _slider(
                context,
                Settings.archiveChannelCapMb,
                1,
                _mb.length,
                enabled: archive,
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                // Stacks the buttons when a label won't fit beside the other,
                // instead of breaking it over two lines.
                child: SettingsActionRow(
                  actions: [
                    SettingsAction(
                      l.archiveApply,
                      FilledButton(
                        onPressed:
                            archive &&
                                (_index[0] != _saved[0] ||
                                    _index[1] != _saved[1])
                            ? _apply
                            : null,
                        child: Text(l.archiveApply),
                      ),
                    ),
                    SettingsAction(
                      l.archiveAbandon,
                      FilledButton(
                        onPressed: archive ? _abandon : null,
                        child: Text(l.archiveAbandon),
                      ),
                    ),
                  ],
                ),
              ),
              if (size != null)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.storage,
                        size: 16,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          [
                            l.archiveSize(DataUsageScreen.format(size)),
                            if (kept > 0)
                              l.archiveKeptSize(DataUsageScreen.format(kept)),
                          ].join(' · '),
                          style: note,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
