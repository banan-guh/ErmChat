import 'dart:async';

import 'package:flutter/material.dart';

import '../chat/chat.dart';
import '../l10n/l10n.dart';
import '../services/pip_service.dart';
import '../services/stream_player_controller.dart';
import '../util/chrome_theme.dart';
import '../widgets/chat_body.dart' show ComposerPaneSlot;
import '../widgets/stream_player_view.dart';
import 'channel_stack.dart';
import 'home_app_bar.dart';
import '../widgets/design_tokens.dart';

// Hide stacked video when the keyboard leaves under 9 chat lines;
// audio keeps playing. Split out so unit tests cover it.
bool shouldShowStreamVideo({
  required double maxWidth,
  required double maxHeight,
  required double keyboardH,
  required double inputH,
  required double chatFontSize,
  double stackedScale = 1.0,
}) {
  if (keyboardH <= 0) return true;
  final streamH = maxWidth * 9 / 16 * stackedScale;
  // maxHeight already excludes the keyboard; never subtract it again.
  return maxHeight - streamH - inputH >= chatFontSize * 9;
}

// Video stays at one tree position so its WebView survives toggles. Hidden
// video keeps full size in a 1px clip, so audio plays and nothing resizes.
// Never Visibility/Offstage: it red-screens with the keyboard resize.
// [scale] shrinks 16:9 height (0.5 to 1.0); [onResize] reports scale deltas.
Widget buildStackedPlayer({
  required bool show,
  required Widget video,
  required Widget audioBar,
  double scale = 1.0,
  void Function(double deltaScale)? onResize,
  VoidCallback? onResizeEnd,
}) {
  return LayoutBuilder(
    builder: (context, constraints) {
      final w = constraints.maxWidth;
      final base = w * 9 / 16;
      final h = base * scale.clamp(0.5, 1.0);
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: w,
            height: show ? h : StreamPanels.hiddenVideoHeight,
            child: Stack(
              children: [
                ClipRect(
                  child: OverflowBox(
                    maxWidth: w,
                    maxHeight: h,
                    alignment: Alignment.topCenter,
                    child: SizedBox(width: w, height: h, child: video),
                  ),
                ),
                if (show && onResize != null)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    height: 16,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onVerticalDragUpdate: (details) =>
                          onResize(details.delta.dy / base),
                      onVerticalDragEnd: (_) => onResizeEnd?.call(),
                      child: Center(
                        child: Container(
                          width: 36,
                          height: 4,
                          decoration: const BoxDecoration(
                            color: Colors.grey,
                            borderRadius: BorderRadius.all(
                              Radius.circular(Radii.small),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (!show) audioBar,
        ],
      );
    },
  );
}

/// Width of the split's drag handle between player and chat.
const double _splitHandleW = 16;

class StreamPanels {
  StreamPanels({
    required this.streamPlayer,
    required this.pipService,
    required this.chat,
    required this.channelsPending,
    required this.channels,
    required this.homeAppBar,
    required this.selectedChannel,
    required this.markDirty,
    required this.setStreamState,
    required this.chatFontSize,
    required this.isFullscreen,
    required this.theaterChatVisible,
    required this.toggleTheaterChat,
    required this.onChannelChanged,
  });

  // Clipped-alive video strip when the keyboard hides the picture.
  static const hiddenVideoHeight = 1.0;

  final StreamPlayerController streamPlayer;
  final PipService pipService;
  final Chat chat;

  final bool Function() channelsPending;
  final ChannelPanels channels;
  final HomeAppBar homeAppBar;
  final String? Function() selectedChannel;
  final VoidCallback markDirty;
  final void Function(void Function() fn) setStreamState;
  final double Function() chatFontSize;
  final bool Function() isFullscreen;
  final bool Function() theaterChatVisible;
  final VoidCallback toggleTheaterChat;
  final void Function(int index) onChannelChanged;

  bool _wasTheaterMode = false;
  bool? _lastAutoEnter;
  bool? _lastPipPlaying;

  void toggleStreamForSelected() {
    if (streamPlayer.isActive) {
      setStreamState(() => streamPlayer.closeStream());
      return;
    }
    final channel = selectedChannel();
    if (channel == null) return;
    setStreamState(() => streamPlayer.toggleStream(channel));
  }

  void onStreamPlayerChanged() {
    final enteringTheater = streamPlayer.isTheaterMode && !_wasTheaterMode;
    _wasTheaterMode = streamPlayer.isTheaterMode;
    markDirty();
    // Auto-enter sent only on flips; mirrors DankChat's auto mode flow.
    final autoEnter = streamPlayer.canPip;
    if (autoEnter != _lastAutoEnter) {
      _lastAutoEnter = autoEnter;
      unawaited(pipService.setAutoEnter(autoEnter));
    }
    // Keeps the PiP play/pause icon truthful; audio icon is static.
    final playing = streamPlayer.pipPlaying;
    if (playing != null && playing != _lastPipPlaying) {
      _lastPipPlaying = playing;
      unawaited(pipService.updatePipActions(playing: playing));
    }
    if (!enteringTheater) return;
    final channel = streamPlayer.currentChannel;
    if (channel == null) return;
    if (selectedChannel() == channel) return;
    if (!chat.contains(channel)) return;
    onChannelChanged(chat.names.indexOf(channel));
  }

  // Hide video when the keyboard leaves under 9 chat lines. inputH is
  // measured post-layout; reading it during build throws.
  bool showStreamVideo({
    required double maxWidth,
    required double maxHeight,
    required double keyboardH,
    required double inputH,
  }) {
    return shouldShowStreamVideo(
      maxWidth: maxWidth,
      maxHeight: maxHeight,
      keyboardH: keyboardH,
      inputH: inputH,
      chatFontSize: chatFontSize(),
      stackedScale: streamPlayer.stackedScale,
    );
  }

  Widget playerView(String channel, {bool visible = true}) {
    return StreamPlayerView(
      key: StreamPlayerView.keyFor(streamPlayer, channel),
      controller: streamPlayer,
      channel: channel,
      visible: visible,
    );
  }

  Widget stackedPlayer(String channel, bool showVideo) {
    final show = showVideo && !streamPlayer.isAudioOnly;
    // Inner video keeps exact size; only the clip height changes.
    final video = playerView(channel, visible: show);
    return StatefulBuilder(
      builder: (context, setLocal) => buildStackedPlayer(
        show: show,
        video: video,
        audioBar: StreamAudioBar(
          key: ValueKey('audio:$channel'),
          controller: streamPlayer,
          channel: channel,
        ),
        scale: streamPlayer.stackedScale,
        onResize: (delta) => setLocal(
          () =>
              streamPlayer.dragStackedScale(streamPlayer.stackedScale + delta),
        ),
        onResizeEnd: () =>
            streamPlayer.setStackedScale(streamPlayer.stackedScale),
      ),
    );
  }

  // Theater: full-bleed video plus chat overlay, after DankChat.
  Widget theater(BuildContext context, String channel) {
    final scheme = Theme.of(context).colorScheme;
    final panelW = (MediaQuery.sizeOf(context).width - 120).clamp(200.0, 320.0);
    return Stack(
      children: [
        Positioned.fill(child: _dismissesKeyboard(playerView(channel))),
        if (theaterChatVisible())
          Positioned(
            top: 0,
            bottom: 0,
            right: 0,
            width: panelW,
            child: ColoredBox(
              color: scheme.surface.withValues(alpha: 0.92),
              child: SafeArea(
                left: false,
                bottom: false,
                child: Column(
                  children: [
                    Expanded(
                      child: channels.channelStack(context, hideChrome: true),
                    ),
                    const ComposerPaneSlot(),
                  ],
                ),
              ),
            ),
          ),
        Positioned(
          bottom: 16,
          right: theaterChatVisible() ? panelW + 8 : 8,
          child: FloatingActionButton.small(
            heroTag: 'theater_chat_toggle',
            tooltip: theaterChatVisible()
                ? context.l10n.hideChat
                : context.l10n.showChat,
            onPressed: toggleTheaterChat,
            child: Icon(
              theaterChatVisible() ? Icons.visibility_off : Icons.visibility,
            ),
          ),
        ),
      ],
    );
  }

  /// Drops the chat pane chrome when the keyboard leaves too little room.
  Widget split(
    BuildContext context,
    String channel,
    double maxWidth, {
    bool hideChrome = false,
  }) {
    return LayoutBuilder(
      builder: (context, constraints) {
        // Past 16:9 the video only gains side bars; stop growing there.
        final maxFrac = (constraints.maxHeight * 16 / 9 / maxWidth).clamp(
          0.2,
          0.8,
        );
        return StatefulBuilder(
          builder: (context, setLocal) {
            final frac = streamPlayer.splitFraction.clamp(0.2, maxFrac);
            return Row(
              children: [
                SizedBox(
                  width: maxWidth * frac,
                  child: _dismissesKeyboard(playerView(channel)),
                ),
                GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  // Fraction follows the handle position, not summed deltas.
                  onHorizontalDragUpdate: (details) {
                    final row = context.findRenderObject()! as RenderBox;
                    final x = row.globalToLocal(details.globalPosition).dx;
                    setLocal(
                      () => streamPlayer.dragSplitFraction(
                        ((x - _splitHandleW / 2) / maxWidth).clamp(
                          0.2,
                          maxFrac,
                        ),
                      ),
                    );
                  },
                  onHorizontalDragEnd: (_) =>
                      streamPlayer.setSplitFraction(streamPlayer.splitFraction),
                  child: const SizedBox(
                    width: _splitHandleW,
                    child: Center(
                      child: SizedBox(
                        width: 4,
                        height: 48,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: Colors.grey,
                            borderRadius: BorderRadius.all(
                              Radius.circular(Radii.small),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: Column(
                    children: [
                      Expanded(
                        child: channels.channelStack(
                          context,
                          hideChrome: hideChrome,
                        ),
                      ),
                      const ComposerPaneSlot(),
                    ],
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  // A stream tap also drops the keyboard (iOS has no back key);
  // taps still reach the player.
  Widget _dismissesKeyboard(Widget child) => Listener(
    onPointerDown: (_) => FocusManager.instance.primaryFocus?.unfocus(),
    child: child,
  );

  /// Whether chat sits beside the stream, matching [bodyColumn]; the
  /// composer then docks under that pane.
  bool chatInPane(BuildContext context) {
    if (streamPlayer.currentChannel == null ||
        streamPlayer.isAudioOnly ||
        streamPlayer.isInPip) {
      return false;
    }
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    if (streamPlayer.isTheaterMode && landscape) return theaterChatVisible();
    return landscape;
  }

  Widget bodyColumn(
    BuildContext context, {
    required bool hideChromeForKeyboard,
    required double maxWidth,
    required double maxHeight,
    required double keyboardH,
    required double composerH,
  }) {
    final channel = streamPlayer.currentChannel;
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final hideChrome = hideChromeForKeyboard;
    // PiP shows the whole activity, so collapse to video-only (DankChat
    // parity); this stays black so one player holds the key.
    if (channel != null && streamPlayer.isInPip) {
      return const Column(
        children: [Expanded(child: ColoredBox(color: Colors.black))],
      );
    }
    if (channel != null &&
        !streamPlayer.isAudioOnly &&
        streamPlayer.isTheaterMode &&
        landscape) {
      return Column(children: [Expanded(child: theater(context, channel))]);
    }
    // Landscape always splits; stacked 16:9 would fill a small phone.
    if (channel != null && !streamPlayer.isAudioOnly && landscape) {
      return Column(
        children: [
          Expanded(
            child: split(context, channel, maxWidth, hideChrome: hideChrome),
          ),
        ],
      );
    }
    // Actions live in the strip unless the theme keeps an app bar; the
    // welcome view keeps the bar, and pending channels count as channels.
    final header = homeAppBar.themeSpec().header;
    final hasChannels = chat.names.isNotEmpty || channelsPending();
    final merged = hasChannels && header != HeaderStyle.appBar;
    final showVideo =
        channel == null ||
        showStreamVideo(
          maxWidth: maxWidth,
          maxHeight: maxHeight + composerH,
          keyboardH: keyboardH,
          inputH: composerH,
        );
    // Welcome keeps the app bar; with channels the player rides the strip.
    return Column(
      children: [
        AnimatedSize(
          duration: Motion.normal,
          curve: Motion.move,
          child: !isFullscreen() && !hideChrome && !merged
              ? homeAppBar.appBar(context)
              : const SizedBox.shrink(),
        ),
        AnimatedSize(
          duration: Motion.normal,
          curve: Motion.move,
          alignment: Alignment.topCenter,
          child: channel == null
              ? const SizedBox(width: double.infinity)
              : stackedPlayer(channel, showVideo),
        ),
        channels.channelTabs(
          context,
          hideChrome: hideChrome,
          merged: merged,
          underStream: channel != null,
        ),
      ],
    );
  }
}
