import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show OverflowBoxFit;

import '../panels/mod_panel.dart';
import '../panels/search.dart';
import '../services/chat_connection_manager.dart' show ChatPhase;
import '../util/chrome_theme.dart';
import '../widgets/media_upload_controller.dart';
import '../widgets/message_input.dart';
import '../widgets/send_hold.dart';
import '../widgets/tabbed_layout.dart' show swipeShown;
import 'composer_controller.dart';
import '../l10n/l10n.dart';
import '../widgets/design_tokens.dart';

// Measures the composer (snackbar margin, video sizing). Shared by the pill
// and the in-flow wrapper so the subtree reparents with its FocusNode;
// mutually exclusive in ChatBody, so never mounted twice.
final inputBarKey = GlobalKey();

// Fallback when the channel is gone; never bumps.
final _emptyVersion = ValueNotifier<int>(0);

// Message input plus connection status row. ChatBody owns bottom padding and
// the chrome shell draws the surface, so the bar stays transparent.
class ComposerBar extends StatelessWidget {
  const ComposerBar({
    super.key,
    required this.controller,
    required this.selectedTabIndex,
    required this.search,
    required this.mod,
    required this.dragTick,
    this.emoteInRow = false,
    this.sendOutside = false,
    this.startItems = const [FieldItem.emote],
    this.endItems = const [FieldItem.send],
    this.actionBuilder,
    this.startSlot,
    this.endSlot,
    this.readOnly = false,
    this.classic = false,
    this.modeRow = false,
    this.hideRowTyping = false,
    this.uploads,
    this.progress,
    this.busyListenable,
    this.isBusy,
  });

  final ComposerController controller;
  final ValueListenable<int> selectedTabIndex;
  final SearchPanels search;
  final ModPanels mod;

  /// Images the keyboard inserts into the chat field.
  final MediaUploadController? uploads;

  /// Share of the running upload or emote reload, shading the classic field.
  final ValueListenable<double?>? progress;

  /// Classic fields animate loading inside the input, not in a busy strip.
  final Listenable? busyListenable;
  final bool Function()? isBusy;

  /// Room modes may ride the island button row instead of the status.
  final bool modeRow;

  /// The row hides while typing, leaving the field as the whole composer.
  final bool hideRowTyping;

  /// Panel tab drag crossings; avoids a HomeScreen rebuild per crossing.
  final Listenable dragTick;

  /// The emote button sits in the island's button row, not the field.
  final bool emoteInRow;

  /// Send sits in the island's row or side column instead of the field.
  final bool sendOutside;

  /// Field row buttons before and after the text field, plus how to build
  /// a chrome action among them.
  final List<FieldItem> startItems;
  final List<FieldItem> endItems;
  final Widget Function(ChromeAction action)? actionBuilder;

  /// Stand-ins for the field row sides, for the layout editor.
  final Widget? startSlot;
  final Widget? endSlot;

  /// Keeps the field from taking focus, for the layout editor.
  final bool readOnly;

  /// Plain outlined field ([ComposerStyle.classic]), with no island.
  final bool classic;

  @override
  Widget build(BuildContext context) {
    final content = ListenableBuilder(
      listenable: _enabledInputs(controller, mod, dragTick),
      builder: (context, _) {
        // Landscape moves the channel status into the hint.
        final landscape =
            MediaQuery.orientationOf(context) == Orientation.landscape;
        // Search borrows the input box with its own controllers, reading the
        // live channel per event so tab flips never leak.
        final searchBorrowed = search.open && search.selectedChannel() != null;
        // Terms borrows the input box while its tab is open.
        final termsBorrowed = !searchBorrowed && mod.termsInputActive;
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (searchBorrowed)
              MessageInput(
                controller: search.field,
                focusNode: search.focusNode,
                onSend: () {},
                onChanged: (q) {
                  final channel = search.selectedChannel();
                  if (channel != null) search.typeQuery(channel, q);
                },
                onSubmitted: (_) => search.focusNode.unfocus(),
                enabled: true,
                hintText: context.l10n.searchHint,
                searchMode: true,
                borderless: !classic,
                prefixOverride: search.closeButton(),
                // With send outside the field, the filter moves out with it.
                suffixOverride: sendOutside ? null : search.filterButton(),
                startItems: const [],
                endItems: const [],
              )
            else if (termsBorrowed)
              MessageInput(
                controller: mod.termsField,
                focusNode: mod.composer.focusNode,
                onSend: mod.submitTerms,
                onSubmitted: (_) => mod.submitTerms(),
                enabled: true,
                hintText: context.l10n.blockTermHint,
                // Matches the chat field's plain hint while the row hides.
                floatHint: hideRowTyping && !classic ? false : true,
                searchMode: true,
                borderless: !classic,
                // Add moves out with send; no stand-in for a moved emote button.
                prefixOverride: emoteInRow ? null : mod.termsPrefixSlot(),
                suffixOverride: sendOutside ? null : mod.termsSubmitSlot(),
                startItems: const [],
                endItems: const [],
              )
            else
              // Hint carries the channel status, following selection and updates.
              _ChannelListener(
                controller: controller,
                selectedTabIndex: selectedTabIndex,
                builder: (context) => MessageInput(
                  controller: controller.messageController,
                  focusNode: controller.focusNode,
                  onSend: controller.send,
                  onSendLongPress: controller.recallLastSent,
                  onSpamStart: controller.sendSwipeMenu()
                      ? controller.startSpam
                      : null,
                  onSpamStop: controller.stopSpam,
                  onTap: controller.onTapClearSuggestions,
                  onEmoteToggle: controller.toggleEmoteMenu,
                  enabled: controller.enabled,
                  hintText: controller.hintText(
                    withStatus: landscape,
                    modesInRow:
                        modeRow &&
                        controller.selectedChannel != null &&
                        modesFitRow(
                          context,
                          controller,
                          controller.selectedChannel!,
                        ),
                  ),
                  inputFormatters: [controller.autocompleteRevert],
                  // Keeps the hint in the line while the row hides.
                  floatHint: hideRowTyping && !classic ? false : null,
                  onContentInserted: uploads == null
                      ? null
                      : (content) => uploads!.uploadInserted(context, content),
                  borderless: !classic,
                  // No island to trace, so uploads and reloads shade the field.
                  fillProgress: classic ? progress : null,
                  busyListenable: classic ? busyListenable : null,
                  isBusy: classic ? isBusy : null,
                  prefixOverride: startSlot,
                  suffixOverride: endSlot,
                  startItems: startItems,
                  endItems: endItems,
                  actionBuilder: actionBuilder,
                  readOnly: readOnly,
                ),
              ),
          ],
        );
      },
    );
    return content;
  }
}

/// What the field's enabled state and borrowed modes follow.
Listenable _enabledInputs(
  ComposerController controller,
  ModPanels mod,
  Listenable dragTick,
) => Listenable.merge([
  controller.cooldownLabel,
  controller.chatConn.connectionStateNotifier,
  // Auth switches must re-render at once, not on the next connection bump.
  controller.twitchAuth,
  mod.termsAdding,
  dragTick,
]);

/// Emote button in the island row, or send down its side, for layouts where
/// the row stays up while typing. Greys with the field; steps aside for
/// search or block terms while they borrow the field.
class ComposerRowButton extends StatelessWidget {
  const ComposerRowButton.emote({
    super.key,
    required this.controller,
    required this.search,
    required this.mod,
    required this.dragTick,
  }) : send = false;

  const ComposerRowButton.send({
    super.key,
    required this.controller,
    required this.search,
    required this.mod,
    required this.dragTick,
  }) : send = true;

  final ComposerController controller;
  final SearchPanels search;
  final ModPanels mod;
  final Listenable dragTick;
  final bool send;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      _enabledInputs(controller, mod, dragTick),
      controller.focusNode,
      controller.modesUnderSend,
    ]),
    builder: (context, _) {
      final searchBorrowed = search.open && search.selectedChannel() != null;
      final termsBorrowed = !searchBorrowed && mod.termsInputActive;
      if (searchBorrowed || termsBorrowed) {
        // Side column holds the field owner's action, in place of send.
        if (!send) return const SizedBox.shrink();
        return Center(
          child: searchBorrowed ? search.filterButton() : mod.termsSubmitSlot(),
        );
      }
      final scheme = Theme.of(context).colorScheme;
      final accent = controller.focusNode.hasFocus
          ? scheme.primary
          : scheme.onSurfaceVariant;
      if (!send) {
        // One of the row's buttons, so it keeps their color through focus.
        return IconButton(
          icon: const Icon(Icons.emoji_emotions_outlined),
          tooltip: context.l10n.pickerEmotes,
          onPressed: controller.toggleEmoteMenu,
        );
      }
      // Send fills its side column; the whole strip is the target.
      final enabled = controller.enabled;
      return Material(
        type: MaterialType.transparency,
        child: SendHold(
          enabled: enabled,
          onRecall: controller.recallLastSent,
          onSpamStart: controller.sendSwipeMenu() ? controller.startSpam : null,
          onSpamStop: controller.stopSpam,
          child: InkWell(
            onTap: enabled ? controller.send : null,
            // Strip dwarfs a button, so ink runs at about half strength.
            splashColor: scheme.onSurface.withValues(alpha: 0.06),
            highlightColor: scheme.onSurface.withValues(alpha: 0.04),
            // Modes under the column push the icon up beside the first line.
            child: Align(
              alignment: controller.modesUnderSend.value
                  ? Alignment.topCenter
                  : Alignment.center,
              child: Padding(
                padding: EdgeInsets.only(
                  top: controller.modesUnderSend.value ? 16 : 0,
                ),
                child: Icon(
                  Icons.send,
                  color: enabled
                      ? accent
                      : scheme.onSurface.withValues(alpha: 0.38),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// Room modes in the button row's free middle when they fit, else the
/// status line. Measures the gap for [modesFitRow] either way.
class ComposerModeRow extends StatelessWidget {
  const ComposerModeRow({
    super.key,
    required this.controller,
    required this.selectedTabIndex,
    required this.search,
    required this.mod,
    required this.dragTick,
    required this.swipePage,
    this.alignStart = false,
    this.sendRoom = 0,
  });

  /// Overflow width past the gap the modes may take; send icon moves up.
  final double sendRoom;

  final ComposerController controller;
  final ValueListenable<int> selectedTabIndex;
  final SearchPanels search;
  final ModPanels mod;
  final Listenable dragTick;

  /// Channel pager's fractional page while moving; modes slide with it.
  final ValueListenable<double?> swipePage;

  /// Modes sit at the gap start for rows whose actions sit right.
  final bool alignStart;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final gap = constraints.maxWidth;
      controller.modeSendRoom = sendRoom;
      if (gap != controller.modeGap.value) {
        // Layout can't notify listeners mid-frame.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (context.mounted) controller.modeGap.value = gap;
        });
      }
      return ListenableBuilder(
        listenable: _enabledInputs(controller, mod, dragTick),
        builder: (context, _) {
          final searchBorrowed =
              search.open && search.selectedChannel() != null;
          if (searchBorrowed) {
            return const SizedBox.shrink();
          }
          return ListenableBuilder(
            listenable: swipePage,
            builder: (context, _) => _ChannelListener(
              controller: controller,
              selectedTabIndex: selectedTabIndex,
              builder: (context) => _swipeSlide(
                swipeShown(
                  controller.chat.names,
                  swipePage.value,
                  controller.selectedChannel,
                ),
                (channel) {
                  final width = _modesWidth(context, controller, channel);
                  final wide = width != null && width > gap;
                  if (channel == controller.selectedChannel) {
                    _noteUnderSend(wide && width <= gap + sendRoom);
                  }
                  if (!modesFitRow(context, controller, channel)) {
                    return const SizedBox.shrink();
                  }
                  final line = Align(
                    alignment: alignStart
                        ? AlignmentDirectional.centerStart
                        : Alignment.center,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: _modeRowPad,
                      ),
                      child: Text(
                        controller.chat
                            .channelFor(channel)!
                            .info
                            .modes
                            .join(' · '),
                        style: _statusStyle(context),
                        maxLines: 1,
                        softWrap: false,
                      ),
                    ),
                  );
                  if (!wide) return line;
                  // Paints under the send column, which keeps every tap; takes
                  // the line height since the row height is unbounded.
                  return OverflowBox(
                    fit: OverflowBoxFit.deferToChild,
                    alignment: AlignmentDirectional.centerStart,
                    minWidth: gap + sendRoom,
                    maxWidth: gap + sendRoom,
                    child: line,
                  );
                },
              ),
            ),
          );
        },
      );
    },
  );

  void _noteUnderSend(bool under) {
    if (controller.modesUnderSend.value == under) return;
    // Build can't notify listeners mid-frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      controller.modesUnderSend.value = under;
    });
  }
}

const double _modeRowPad = 8;

/// Whether [channel]'s room modes fit the button row gap.
bool modesFitRow(
  BuildContext context,
  ComposerController controller,
  String channel,
) {
  final width = _modesWidth(context, controller, channel);
  return width != null &&
      width <= controller.modeGap.value + controller.modeSendRoom;
}

/// [channel]'s modes line width with its padding, or null without modes.
double? _modesWidth(
  BuildContext context,
  ComposerController controller,
  String channel,
) {
  final modes = controller.chat.channelFor(channel)?.info.modes ?? const [];
  if (modes.isEmpty) return null;
  final line = TextPainter(
    text: TextSpan(text: modes.join(' · '), style: _statusStyle(context)),
    textScaler: MediaQuery.textScalerOf(context),
    textDirection: TextDirection.ltr,
    maxLines: 1,
  )..layout();
  final width = line.width;
  line.dispose();
  return width + 2 * _modeRowPad;
}

/// Rebuilds [builder] when the selected channel or its info changes; binds
/// the current channel's notifiers since swipes skip setState.
class _ChannelListener extends StatelessWidget {
  const _ChannelListener({
    required this.controller,
    required this.selectedTabIndex,
    required this.builder,
  });

  final ComposerController controller;
  final ValueListenable<int> selectedTabIndex;
  final WidgetBuilder builder;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: selectedTabIndex,
    builder: (context, _) {
      final info = controller.chat
          .channelFor(controller.selectedChannel ?? '')
          ?.info;
      return ListenableBuilder(
        listenable: Listenable.merge([
          info?.version ?? _emptyVersion,
          info?.statusVersion ?? _emptyVersion,
          controller.chat.loadFailedChannels,
          controller.modeGap,
        ]),
        builder: (context, _) => builder(context),
      );
    },
  );
}

/// Channel status and failed-emote retry lines for the island slots.
class ComposerStatusRow extends StatelessWidget {
  const ComposerStatusRow({
    super.key,
    required this.controller,
    required this.selectedTabIndex,
    required this.search,
    required this.mod,
    required this.dragTick,
    this.modeRow = false,
    this.classic = false,
    this.showStatus = true,
    this.showFailed = true,
  });

  final ComposerController controller;
  final ValueListenable<int> selectedTabIndex;
  final SearchPanels search;
  final ModPanels mod;
  final Listenable dragTick;

  /// See [ComposerBar.modeRow].
  final bool modeRow;

  /// See [ComposerBar.classic]; the line sits left and eases in slower.
  final bool classic;

  /// Hides the stream status when a theme floats it elsewhere.
  final bool showStatus;

  /// Hides the failed-emote retry line when it belongs in another slot.
  final bool showFailed;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    child: ListenableBuilder(
      listenable: _enabledInputs(controller, mod, dragTick),
      builder: (context, _) {
        if (composerStatusHidden(search)) return const SizedBox.shrink();
        return _StatusRow(
          controller: controller,
          selectedTabIndex: selectedTabIndex,
          modeRow: modeRow,
          classic: classic,
          showStatus: showStatus,
          showFailed: showFailed,
        );
      },
    ),
  );
}

/// Hidden while search borrows the field; terms keeps it so island height holds.
bool composerStatusHidden(SearchPanels search) =>
    search.open && search.selectedChannel() != null;

/// Status line text style; explicit so height measures away from the island.
TextStyle _statusStyle(BuildContext context, {Color? color}) {
  final theme = Theme.of(context);
  return (theme.textTheme.bodyMedium ?? const TextStyle()).copyWith(
    fontSize: 12,
    color: color ?? theme.colorScheme.onSurfaceVariant,
  );
}

/// Status row height for [channel], or zero when [hidden]. Each page reserves
/// its channel's height so only the island moves on a switch.
double composerStatusHeight(
  BuildContext context,
  ComposerController controller,
  String channel, {
  bool modeRow = false,
  bool hidden = false,
  bool showStatus = true,
  bool showFailed = true,
}) {
  if (hidden) return 0;
  final lines = _statusLines(
    context,
    controller,
    channel,
    modeRow: modeRow,
    showStatus: showStatus,
    showFailed: showFailed,
  );
  return _statusRowHeight(lines, _statusLineHeight(context));
}

/// What the status row shows for [channel]: portrait status line plus the
/// failed-emote and join-retry flags.
({String status, bool failed, bool joinFailed}) _statusLines(
  BuildContext context,
  ComposerController controller,
  String channel, {
  required bool modeRow,
  bool showStatus = true,
  bool showFailed = true,
}) {
  final portrait = MediaQuery.orientationOf(context) != Orientation.landscape;
  return (
    status: showStatus && portrait
        ? _footerStatus(context, controller, channel, modeRow: modeRow)
        : '',
    failed:
        showFailed &&
        controller.chat.loadFailedChannels.value.contains(channel),
    joinFailed: showFailed && controller.chatConn.isChannelJoinFailed(channel),
  );
}

/// One status line's height: its text and the gap under it.
double _statusLineHeight(BuildContext context) {
  final line = TextPainter(
    text: TextSpan(text: 'M', style: _statusStyle(context)),
    textScaler: MediaQuery.textScalerOf(context),
    textDirection: TextDirection.ltr,
    maxLines: 1,
  )..layout();
  final h = line.height + 4;
  line.dispose();
  return h;
}

double _statusRowHeight(
  ({String status, bool failed, bool joinFailed}) lines,
  double lineH,
) {
  if (lines.status.isEmpty && !lines.failed && !lines.joinFailed) return 0;
  return (lines.status.isEmpty ? 0 : lineH) +
      (lines.failed ? lineH : 0) +
      (lines.joinFailed ? lineH : 0) +
      _statusFoot;
}

/// Status line text; names the connection state while the pipe is down so a
/// drop stays visible in portrait.
String _footerStatus(
  BuildContext context,
  ComposerController controller,
  String channel, {
  required bool modeRow,
}) {
  switch (controller.chatConn.connectPhase) {
    case ChatPhase.connecting:
      return controller.strings().connectingHint;
    case ChatPhase.reconnecting:
      return controller.strings().reconnectingHint;
    case ChatPhase.online:
      break;
  }
  final info = controller.chat.channelFor(channel)?.info;
  if (info == null) return '';
  return modeRow && modesFitRow(context, controller, channel)
      ? info.stream
      : info.status;
}

/// Room under the status lines clearing the island's rounded edge.
const double _statusFoot = 4;

/// Channel status plus the failed-emote retry link.
class _StatusRow extends StatelessWidget {
  const _StatusRow({
    required this.controller,
    required this.selectedTabIndex,
    required this.modeRow,
    required this.classic,
    required this.showStatus,
    required this.showFailed,
  });

  final ComposerController controller;
  final ValueListenable<int> selectedTabIndex;
  final bool modeRow;
  final bool classic;
  final bool showStatus;
  final bool showFailed;

  @override
  Widget build(BuildContext context) => _ChannelListener(
    controller: controller,
    selectedTabIndex: selectedTabIndex,
    builder: (context) {
      final channel = controller.selectedChannel;
      return AnimatedSize(
        duration: Motion.fast,
        curve: Motion.move,
        alignment: Alignment.topCenter,
        child: channel == null
            ? const SizedBox.shrink()
            : _lines(context, channel),
      );
    },
  );

  Widget _lines(BuildContext context, String channel) {
    final lines = _statusLines(
      context,
      controller,
      channel,
      modeRow: modeRow,
      showStatus: showStatus,
      showFailed: showFailed,
    );
    final lineH = _statusLineHeight(context);
    final offline = controller.chatConn.connectPhase != ChatPhase.online;
    // Sized by the same numbers [composerStatusHeight] predicts.
    return SizedBox(
      height: _statusRowHeight(lines, lineH),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: classic
            ? CrossAxisAlignment.start
            : CrossAxisAlignment.center,
        children: [
          if (lines.status.isNotEmpty)
            SizedBox(
              height: lineH,
              child: Padding(
                padding: EdgeInsets.only(
                  left: classic ? 20 : 12,
                  right: 12,
                  bottom: 4,
                ),
                child: offline
                    // Dropped pipe keeps its state here, tappable to retry.
                    ? InkWell(
                        onTap: controller.chatConn.forceReconnect,
                        child: Text(
                          lines.status,
                          style: _statusStyle(
                            context,
                            color: Theme.of(context).colorScheme.primary,
                          ).copyWith(decoration: TextDecoration.underline),
                          textAlign: classic
                              ? TextAlign.left
                              : TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      )
                    : Text(
                        lines.status,
                        style: _statusStyle(context),
                        textAlign: classic ? TextAlign.left : TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
            ),
          if (lines.failed)
            SizedBox(
              height: lineH,
              child: Padding(
                padding: EdgeInsets.only(left: classic ? 20 : 0, bottom: 4),
                child: InkWell(
                  onTap: () => controller.chatConn.retryChannelData(channel),
                  child: Text(
                    context.l10n.retryFailedEmotes,
                    style: _statusStyle(
                      context,
                      color: Theme.of(context).colorScheme.primary,
                    ).copyWith(decoration: TextDecoration.underline),
                    maxLines: 1,
                  ),
                ),
              ),
            ),
          if (lines.joinFailed)
            SizedBox(
              height: lineH,
              child: Padding(
                padding: EdgeInsets.only(left: classic ? 20 : 0, bottom: 4),
                child: InkWell(
                  // Re-runs the join now instead of waiting for the sweep.
                  onTap: () =>
                      unawaited(controller.chatConn.subscribeChannel(channel)),
                  child: Text(
                    context.l10n.joinFailedRetry,
                    style: _statusStyle(
                      context,
                      color: Theme.of(context).colorScheme.primary,
                    ).copyWith(decoration: TextDecoration.underline),
                    maxLines: 1,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Each channel's [build] at its page offset, clipped so chrome slides with
/// its page mid-swipe. Keyed by channel to keep state when a swipe starts.
Widget _swipeSlide(
  List<(String, double)> shown,
  Widget Function(String channel) build,
) => LayoutBuilder(
  builder: (context, constraints) => ClipRect(
    child: Stack(
      alignment: Alignment.center,
      children: [
        for (final (channel, dx) in shown)
          Transform.translate(
            key: ValueKey(channel),
            offset: Offset(dx * constraints.maxWidth, 0),
            child: build(channel),
          ),
      ],
    ),
  ),
);
