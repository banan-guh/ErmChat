import 'dart:async';
import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../eventsub/decode/events.dart';
import '../l10n/l10n.dart';
import '../services/emote_manager.dart';
import '../services/mod_actions.dart' show ModResult;
import 'chat_widget_cards.dart';
import 'chat_widget_cutout.dart';
import 'seven_tv_paint_service.dart';

// Chat overlay widgets: hype train, poll, prediction and pin cards.
class BroadcastWidgets {
  BroadcastWidgets({required this.selectedChannel, this.emotes, this.paints, this.messageColor, this.onPinRefresh});

  /// Renders emotes in pinned messages; null shows plain text.
  final EmoteLookupSource? emotes;

  /// Paints pin senders' names; null leaves them plain.
  final SevenTvPaintService? paints;

  /// Chat color of a buffered message, coloring a pin's sender when the pin carries none.
  final String? Function(String channel, String messageId)? messageColor;

  /// Re-reads a channel's pin from Helix; PubSub can miss an unpin, so a shown pin re-reads
  /// until removed. Wired by the pipeline after build.
  void Function(String channel)? onPinRefresh;

  final String? Function() selectedChannel;
  final notifier = ValueNotifier<int>(0);

  final hypeTrains = <String, HypeTrainEvent>{};
  final polls = <String, PollEvent>{};
  final predictions = <String, PredictionEvent>{};
  final pins = <String, PinnedMessageEvent>{};

  // Lapses timed pins, which get no unpin event.
  final _pinExpiry = <String, Timer>{};

  // Fallback expiry for transient cards whose end event never arrived.
  final _hypeExpiry = <String, Timer>{};
  final _pollExpiry = <String, Timer>{};
  final _predictionExpiry = <String, Timer>{};

  static const _hypeTrainTtl = Duration(minutes: 5);
  static const _pollTtl = Duration(minutes: 30);
  static const _predictionTtl = Duration(hours: 1);

  // Re-reads the selected channel's pin, which can outlive a missed unpin; background channels
  // keep cards but cost no read.
  final _pinRefresh = <String, Timer>{};
  final widgetsMinimized = <String, bool>{};
  // One card pager per channel: two channels' cards show mid-swipe.
  final _pageCtrls = <String, PageController>{};

  PageController pageCtrlFor(String channel) => _pageCtrls.putIfAbsent(channel, PageController.new);

  bool mounted = true;

  void dispose() {
    mounted = false;
    for (final timers in [_pinExpiry, _pinRefresh, _hypeExpiry, _pollExpiry, _predictionExpiry]) {
      for (final t in timers.values) {
        t.cancel();
      }
    }
    for (final c in _pageCtrls.values) {
      c.dispose();
    }
    notifier.dispose();
  }

  // Live poll, prediction and hype train events always replace what the
  // channel shows; pins always show too. End events clear the card.
  void onHypeTrain(HypeTrainEvent event) {
    if (!mounted) return;
    final channel = event.channel;
    if (event.kind == HypeTrainKind.end) {
      _dropHypeTrain(channel);
      return;
    }
    final shown = _shownCard();
    final previous = hypeTrains[channel];
    final expiresAt = event.expiresAt ?? (event.kind == HypeTrainKind.begin ? null : previous?.expiresAt);
    hypeTrains[channel] = expiresAt != event.expiresAt ? event.withExpiresAt(expiresAt) : event;
    _armCardExpiry(_hypeExpiry, channel, expiresAt, _hypeTrainTtl, _dropHypeTrain);
    notifier.value++;
    _clampPage(shown);
  }

  void onPoll(PollEvent event) {
    if (!mounted) return;
    final channel = event.channel;
    if (event.kind == PollKind.end) {
      _dropPoll(channel);
      return;
    }
    final shown = _shownCard();
    polls[channel] = event;
    _armCardExpiry(_pollExpiry, channel, null, _pollTtl, _dropPoll);
    notifier.value++;
    _clampPage(shown);
  }

  void onPrediction(PredictionEvent event) {
    if (!mounted) return;
    final channel = event.channel;
    if (event.kind == PredictionKind.end) {
      _dropPrediction(channel);
      return;
    }
    final shown = _shownCard();
    predictions[channel] = event;
    _armCardExpiry(_predictionExpiry, channel, null, _predictionTtl, _dropPrediction);
    notifier.value++;
    _clampPage(shown);
  }

  /// Arms [channel]'s fallback removal at [deadline], or [ttl] from now when
  /// the event gives no deadline.
  void _armCardExpiry(
    Map<String, Timer> timers,
    String channel,
    DateTime? deadline,
    Duration ttl,
    void Function(String) expire,
  ) {
    timers.remove(channel)?.cancel();
    final left = deadline?.difference(DateTime.now());
    final delay = left == null ? ttl : (left.isNegative ? Duration.zero : left);
    timers[channel] = Timer(delay, () => expire(channel));
  }

  void _dropHypeTrain(String channel) {
    _hypeExpiry.remove(channel)?.cancel();
    if (!hypeTrains.containsKey(channel) || !mounted) return;
    final shown = _shownCard();
    hypeTrains.remove(channel);
    notifier.value++;
    _clampPage(shown);
  }

  void _dropPoll(String channel) {
    _pollExpiry.remove(channel)?.cancel();
    if (!polls.containsKey(channel) || !mounted) return;
    final shown = _shownCard();
    polls.remove(channel);
    notifier.value++;
    _clampPage(shown);
  }

  void _dropPrediction(String channel) {
    _predictionExpiry.remove(channel)?.cancel();
    if (!predictions.containsKey(channel) || !mounted) return;
    final shown = _shownCard();
    predictions.remove(channel);
    notifier.value++;
    _clampPage(shown);
  }

  void onPinned(PinnedMessageEvent event) {
    if (!mounted) return;
    final shown = _shownCard();
    final channel = event.channel;
    if (event.removed) {
      if (event.id.isNotEmpty && pins[channel]?.id != event.id) return;
      _dropPin(channel);
    } else {
      if (_dismissedPins.containsKey(event.messageId)) return;
      _pinExpiry.remove(channel)?.cancel();
      _pinRefresh.remove(channel)?.cancel();
      pins[channel] = event.senderColor != null
          ? event
          : event.withSenderColor(messageColor?.call(channel, event.messageId));
      final left = event.endsAt?.difference(DateTime.now());
      if (left != null) {
        _pinExpiry[channel] = Timer(left.isNegative ? Duration.zero : left, () => _dropPin(channel));
      }
      _armPinRefresh(channel);
    }
    notifier.value++;
    _clampPage(shown);
  }

  /// Polls [channel]'s pin only while selected; a missed unpin on a background channel stays
  /// hidden until viewed.
  void _armPinRefresh(String channel) {
    if (onPinRefresh == null || channel != selectedChannel()) return;
    _pinRefresh[channel]?.cancel();
    _pinRefresh[channel] = Timer.periodic(const Duration(minutes: 5), (_) => onPinRefresh!(channel));
  }

  /// Moves the pin re-read to the newly selected channel.
  void onSelectionChanged(String? channel) {
    for (final timer in _pinRefresh.values) {
      timer.cancel();
    }
    _pinRefresh.clear();
    if (channel != null && pins.containsKey(channel)) _armPinRefresh(channel);
  }

  /// Pins the user closed (message id to channel); a repeat push of the same pin stays hidden.
  final _dismissedPins = <String, String>{};

  /// Hides [channel]'s current pin on this device; a new pin still shows.
  void dismissPin(String channel) {
    final pin = pins[channel];
    if (pin == null) return;
    _dismissedPins[pin.messageId] = channel;
    _dropPin(channel);
  }

  void _dropPin(String channel) {
    _pinExpiry.remove(channel)?.cancel();
    _pinRefresh.remove(channel)?.cancel();
    if (!pins.containsKey(channel) || !mounted) return;
    final shown = _shownCard();
    pins.remove(channel);
    notifier.value++;
    _clampPage(shown);
  }

  /// [unpin], when the user moderates [channel], offers Unpin on its pin.
  List<Widget> pagesFor(String channel, {Future<ModResult> Function(PinnedMessageEvent pin)? unpin}) {
    final result = <Widget>[];
    final pin = pins[channel];
    if (pin != null) {
      result.add(
        PinnedMessageCard(
          key: ValueKey(pin.id),
          event: pin,
          emotes: emotes,
          paints: paints,
          onDismiss: () => dismissPin(channel),
          onUnpin: unpin != null && pin.messageId.isNotEmpty ? () => unpin(pin) : null,
        ),
      );
    }
    final poll = polls[channel];
    if (poll != null) result.add(PollCard(event: poll));
    final prediction = predictions[channel];
    if (prediction != null) result.add(PredictionCard(event: prediction));
    final hypeTrain = hypeTrains[channel];
    if (hypeTrain != null) result.add(HypeTrainCard(event: hypeTrain));
    return result;
  }

  List<_Card> _cardsFor(String channel) => [
    if (pins.containsKey(channel)) _Card.pin,
    if (polls.containsKey(channel)) _Card.poll,
    if (predictions.containsKey(channel)) _Card.prediction,
    if (hypeTrains.containsKey(channel)) _Card.hypeTrain,
  ];

  /// The card showing when each channel's cutout was minimized; the bar previews it and restore returns to it.
  final _focused = <String, _Card>{};

  // Measured card heights per channel, outliving the cutout so a restore opens at size.
  final _cardHeights = <String, Map<Object, double>>{};

  /// Channels whose cards the user restored while folded for room; cleared once room returns.
  final _keptOpen = <String>{};

  /// [room] is the height left below the cards' top. Cards taking over half of it fold
  /// to the bar until restored; open cards never run past [room].
  Widget? buildOverlay(
    String channel, {
    required double room,
    required void Function(String, bool) onMinimizeChanged,
    Future<ModResult> Function(PinnedMessageEvent pin)? unpin,
  }) {
    final pages = pagesFor(channel, unpin: unpin);
    if (pages.isEmpty) return null;
    final cards = _cardsFor(channel);
    final ctrl = pageCtrlFor(channel);
    final heights = _cardHeights.putIfAbsent(channel, () => {});
    // The displayed height is capped, so a tall card is not cramped by itself.
    final tallest = cards.map((c) => min(heights[c] ?? 0.0, ChatWidgetCutout.maxHeight)).fold(0.0, max);
    final cramped = tallest > room / 2;
    if (!cramped) _keptOpen.remove(channel);
    void minimize() {
      final now = _cardsFor(channel);
      final page = ctrl.positions.length == 1 ? ctrl.page ?? 0 : 0.0;
      if (now.isNotEmpty) {
        _focused[channel] = now[page.round().clamp(0, now.length - 1)];
      }
      onMinimizeChanged(channel, true);
    }

    if ((widgetsMinimized[channel] ?? false) || (cramped && !_keptOpen.contains(channel))) {
      final focus = cards.contains(_focused[channel]) ? _focused[channel]! : cards.first;
      void restore() {
        // A fresh pager opens on the focused card instead of jumping there.
        final old = _pageCtrls[channel];
        _pageCtrls[channel] = PageController(initialPage: cards.indexOf(focus));
        if (cramped) _keptOpen.add(channel);
        onMinimizeChanged(channel, false);
        WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
      }

      return ChatWidgetSurface(
        key: ValueKey(channel),
        minimized: true,
        bar: ChatWidgetMinimizedBar(
          label: _labelFor(channel, focus),
          icon: _iconFor(focus),
          onRestore: restore,
          pin: focus == _Card.pin ? pins[channel] : null,
          emotes: emotes,
          paints: paints,
        ),
        cards: const SizedBox.shrink(),
        onTap: restore,
      );
    }
    return ChatWidgetSurface(
      key: ValueKey(channel),
      minimized: false,
      bar: const SizedBox.shrink(),
      cards: ChatWidgetCutout(
        pages: pages,
        ids: cards,
        heights: heights,
        room: room,
        controller: ctrl,
        onMinimize: minimize,
      ),
      onTap: minimize,
    );
  }

  String Function(AppLocalizations) _labelFor(String channel, _Card card) => switch (card) {
    _Card.pin => (l) => l.pinned,
    _Card.poll => (_) => polls[channel]?.title ?? '',
    _Card.prediction => (_) => predictions[channel]?.title ?? '',
    _Card.hypeTrain => (l) {
      final train = hypeTrains[channel];
      if (train == null) return l.hypeTrain;
      return '${l.hypeTrain} ${l.hypeTrainLevel(train.level)} · '
          '${hypeTrainPercent(train)}%';
    },
  };

  static IconData _iconFor(_Card card) => switch (card) {
    _Card.pin => Icons.push_pin_outlined,
    _Card.poll => Icons.poll_outlined,
    _Card.prediction => Icons.emoji_events_outlined,
    _Card.hypeTrain => Icons.train_outlined,
  };

  /// The card on screen for the selected channel, before a change reorders the pager.
  _Card? _shownCard() {
    final channel = selectedChannel();
    if (channel == null) return null;
    final ctrl = _pageCtrls[channel];
    if (ctrl == null || ctrl.positions.length != 1) return null;
    final cards = _cardsFor(channel);
    final idx = ctrl.page?.round() ?? 0;
    return idx >= 0 && idx < cards.length ? cards[idx] : null;
  }

  /// Keeps the pager on [shown] after cards come or go, else clamps it.
  void _clampPage([_Card? shown]) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final channel = selectedChannel();
      if (!mounted || channel == null) return;
      final pageCtrl = pageCtrlFor(channel);
      if (pageCtrl.positions.length != 1) return;
      final pages = pagesFor(channel).length;
      if (pages == 0) return;
      final idx = pageCtrl.page?.round() ?? 0;
      final at = shown == null ? -1 : _cardsFor(channel).indexOf(shown);
      if (at >= 0) {
        if (at != idx) pageCtrl.jumpToPage(at);
      } else if (idx >= pages) {
        pageCtrl.jumpToPage(pages - 1);
      }
    });
  }

  // Drop all state for a removed channel.
  void clearChannel(String channel) {
    hypeTrains.remove(channel);
    polls.remove(channel);
    predictions.remove(channel);
    _hypeExpiry.remove(channel)?.cancel();
    _pollExpiry.remove(channel)?.cancel();
    _predictionExpiry.remove(channel)?.cancel();
    _pinExpiry.remove(channel)?.cancel();
    _pinRefresh.remove(channel)?.cancel();
    pins.remove(channel);
    _dismissedPins.removeWhere((_, c) => c == channel);
    widgetsMinimized.remove(channel);
    _focused.remove(channel);
    _keptOpen.remove(channel);
    _cardHeights.remove(channel);
    _pageCtrls.remove(channel)?.dispose();
  }

  void setMinimized(String channel, bool minimized) {
    widgetsMinimized[channel] = minimized;
    notifier.value++;
  }
}

enum _Card { pin, poll, prediction, hypeTrain }
