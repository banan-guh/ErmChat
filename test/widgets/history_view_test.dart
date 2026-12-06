import 'dart:collection';

import 'package:ermchat/chat/channel/messages.dart';
import 'package:ermchat/l10n/l10n.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/util/fake_history.dart';
import 'package:ermchat/util/history_timeline.dart';
import 'package:ermchat/widgets/chat_message_tile.dart';
import 'package:ermchat/widgets/chat_rows.dart';
import 'package:ermchat/widgets/island_metrics.dart';
import 'package:ermchat/widgets/history_days.dart';
import 'package:ermchat/widgets/history_view.dart';
import 'package:ermchat/widgets/message_builder.dart';
import 'package:ermchat/widgets/row_gate.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/services/third_party_badge_service.dart';
import 'package:ermchat/util/settings.dart';
import 'package:flutter/foundation.dart'
    show ValueListenable, debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const double _inset = 50;
const String _ch = FakeHistory.testChannel;

/// A tile cache that counts the tiles built into it.
class _CountingTiles extends MapBase<String?, Widget> {
  final _tiles = <String?, Widget>{};
  int built = 0;

  @override
  Widget? operator [](Object? key) => _tiles[key];

  @override
  void operator []=(String? key, Widget value) {
    built++;
    _tiles[key] = value;
  }

  @override
  void clear() => _tiles.clear();

  @override
  Iterable<String?> get keys => _tiles.keys;

  @override
  Widget? remove(Object? key) => _tiles.remove(key);
}

/// Rows, streams, clears and stream changes a test scripts. [small] is a
/// channel of [n] rows half an hour apart: less than a screen.
class _ListSource implements HistorySource {
  _ListSource(this.rows);

  _ListSource.small(int n)
    : rows = [
        for (var i = 0; i < n; i++)
          TwitchMessage(
            login: 'small',
            text: 'small $i',
            messageId: 'small-$i',
            channel: _ch,
            timestamp: t0.add(Duration(minutes: 30 * i)),
          ),
      ];

  static final DateTime t0 = DateTime.utc(2026, 10, 14, 10);
  final List<TwitchMessage> rows;
  List<HistoryStream> streamList = const [];
  int newestReads = 0;
  int streamReads = 0;
  final List<void Function(HistoryClear)> _clears = [];
  final List<void Function()> _streamWatchers = [];

  void clear(HistoryClear c) {
    for (final f in _clears) {
      f(c);
    }
  }

  void streamsChanged() {
    for (final f in _streamWatchers) {
      f();
    }
  }

  @override
  DateTime now() => rows.last.timestamp.add(const Duration(minutes: 30));

  @override
  Future<List<TwitchMessage>> older(DateTime time) async => [
    for (final r in rows)
      if (!r.timestamp.isAfter(time)) r,
  ];

  @override
  Future<List<TwitchMessage>> newer(DateTime time) async => [
    for (final r in rows)
      if (!r.timestamp.isBefore(time)) r,
  ];

  @override
  Future<List<TwitchMessage>> around(DateTime time) async => rows;

  @override
  Future<List<TwitchMessage>> newest() async {
    newestReads++;
    return rows;
  }

  @override
  Future<List<HistoryStream>> streams() async {
    streamReads++;
    return streamList;
  }

  @override
  Future<ActivityRail?> rail(List<HistoryStream> streams) async => ActivityRail(
    from: rows.first.timestamp,
    to: now(),
    bucket: const Duration(minutes: 30),
    counts: List.filled(rows.length + 1, 1),
  );

  @override
  void Function() watchClears(void Function(HistoryClear clear) onClear) {
    _clears.add(onClear);
    return () => _clears.remove(onClear);
  }

  @override
  void Function() watchStreams(void Function() onChange) {
    _streamWatchers.add(onChange);
    return () => _streamWatchers.remove(onChange);
  }
}

/// [rows] read in 256-row blocks, the way the archive reads: around a time
/// gives its block and the next, older gives the block holding the time, up
/// to and including it.
/// Records where each read of older rows starts.
class _OlderCounting extends _ListSource {
  _OlderCounting(super.rows);

  final olderFrom = <DateTime>[];

  @override
  Future<List<TwitchMessage>> older(DateTime time) {
    olderFrom.add(time);
    return super.older(time);
  }
}

class _BlockSource extends _ListSource {
  _BlockSource(super.rows);

  static const int _block = 256;

  int _blockOf(DateTime t) {
    final i = rows.lastIndexWhere((r) => !r.timestamp.isAfter(t));
    return i < 0 ? 0 : i ~/ _block;
  }

  List<TwitchMessage> _blocks(int from, int to) => rows.sublist(
    (from * _block).clamp(0, rows.length),
    (to * _block).clamp(0, rows.length),
  );

  @override
  Future<List<TwitchMessage>> around(DateTime time) async {
    final b = _blockOf(time);
    return _blocks(b, b + 2);
  }

  @override
  Future<List<TwitchMessage>> older(DateTime time) async {
    final b = _blockOf(time);
    return [
      for (final r in _blocks(b, b + 1))
        if (!r.timestamp.isAfter(time)) r,
    ];
  }
}

/// Has no rail on the first read, like an archive with nothing sealed yet.
class _EmptyFirstRail extends FakeHistorySource {
  _EmptyFirstRail(super.channel);

  bool _first = true;

  @override
  Future<ActivityRail?> rail(List<HistoryStream> streams) async {
    if (!_first) return super.rail(streams);
    _first = false;
    return null;
  }
}

/// Turns repeat folding on for a test, since it defaults off.
Future<void> _foldPrefs() async {
  SharedPreferences.setMockInitialValues({'compact_repeats': 20.0});
  await Settings.bind();
}

Future<void> _pumpView(
  WidgetTester tester, {
  List<TwitchMessage> Function()? live,
  Listenable? liveVersion,
  HistorySource? source,
  ValueNotifier<bool>? atBottom,
  Map<String, Map<String?, Widget>>? tileCache,
  ValueNotifier<DateTime?>? jumpRequest,
  ValueNotifier<bool>? calendarRequest,
  HistoryActions? actions,
  bool liveFirst = true,
  List<TwitchMessage>? newestRows,
  bool settle = true,
  bool compact = false,
  ValueListenable<bool>? activeListenable,
  String? Function()? ownLogin,
  IslandMetrics? metrics,
}) async {
  FakeHistory.loadDelay = Duration.zero;
  tester.view.physicalSize = const Size(400, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final em = EmoteManager();
  addTearDown(em.dispose);
  final builder = MessageBuilder(
    emoteSource: em,
    badgeService: TwitchBadgeService(),
    thirdPartyBadgeService: ThirdPartyBadgeService(),
    onShowEmoteSheet: (_) {},
  );
  HistoryView view({bool active = true}) => HistoryView(
    channel: _ch,
    source: source ?? FakeHistorySource(_ch),
    active: active,
    rows: ChatRows(
      channel: _ch,
      messageBuilder: builder,
      onShowUserProfile: (_, _, _, {displayName}) {},
    ),
    debugControls: true,
    tileCache: tileCache,
    jumpRequest: jumpRequest,
    calendarRequest: calendarRequest,
    actions: actions,
    atBottomNotifier: atBottom,
    live: live,
    liveFirst: liveFirst,
    newestRows: newestRows,
    liveVersion: liveVersion,
    compact: compact,
    ownLogin: ownLogin,
    topPadding: _inset,
  );
  Widget host(Widget child) =>
      metrics == null ? child : IslandScope(metrics: metrics, child: child);
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: activeListenable == null
            ? host(view())
            : ValueListenableBuilder<bool>(
                valueListenable: activeListenable,
                builder: (_, active, _) => host(view(active: active)),
              ),
      ),
    ),
  );
  if (!settle) return;
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pump();
  await tester.pump();
}

/// Top and bottom of the built list items, in global coordinates.
({double top, double bottom, Set<String> keys}) _items(WidgetTester tester) {
  var top = double.infinity;
  var bottom = double.negativeInfinity;
  final keys = <String>{};
  final scrollable = tester.getRect(find.byType(CustomScrollView));
  final keyed = find.byWidgetPredicate(
    (w) => w is KeyedSubtree || w is RowGate,
  );
  for (final e in keyed.evaluate()) {
    final key = e.widget.key;
    if (key is! ValueKey<String>) continue;
    final box = e.renderObject;
    if (box is! RenderBox || !box.attached) continue;
    final rect = box.localToGlobal(Offset.zero) & box.size;
    if (rect.bottom < scrollable.top || rect.top > scrollable.bottom) continue;
    keys.add(key.value);
    if (rect.top < top) top = rect.top;
    if (rect.bottom > bottom) bottom = rect.bottom;
  }
  return (top: top, bottom: bottom, keys: keys);
}

/// Asks for the days, as the menu's calendar does.
Future<void> _openDays(
  WidgetTester tester,
  ValueNotifier<bool> calendar,
) async {
  calendar.value = true;
  await _settle(tester);
}

bool _daysOpen(WidgetTester tester) =>
    find.byType(HistoryDays).evaluate().isNotEmpty &&
    tester.widget<HistoryDays>(find.byType(HistoryDays)).open.value;

/// Opens the [i]th day of the open days (from the end when negative), then
/// touches its waveform at [at] (0 its start, 1 its end) and lets go. The
/// drawer fills the screen's right side; rows stack from its bottom at 56px
/// inside an 8px pad, and the waveform runs from 48px down to 12px up.
Future<void> _pickDay(WidgetTester tester, int i, double at) async {
  final screen = tester.view.physicalSize / tester.view.devicePixelRatio;
  final n = tester
      .widget<HistoryDays>(find.byType(HistoryDays))
      .rail
      .days
      .length;
  final row = i < 0 ? n + i : i;
  final x = screen.width - 20;
  // The list scrolls when the days overflow: bring the row to the middle.
  final scrollable = tester.state<ScrollableState>(
    find.descendant(
      of: find.byWidgetPredicate((w) => w is ListView && w.itemExtent == 56),
      matching: find.byType(Scrollable),
    ),
  );
  final k = n - 1 - row;
  final p = scrollable.position;
  p.jumpTo((k * 56.0 + 28 - screen.height / 2).clamp(0.0, p.maxScrollExtent));
  await tester.pump();
  await tester.tapAt(Offset(x, screen.height - 8 - (k + 0.5) * 56 + p.pixels));
  await _settle(tester);
  const top = 48.0;
  final height = screen.height - top - 12;
  // A drag from the middle, so an end of the waveform is reached by running
  // past it; a touch beyond it clamps to its end.
  final drag = await tester.startGesture(Offset(x, screen.height / 2));
  final y = at <= 0
      ? -40.0
      : at >= 1
      ? screen.height + 40
      : top + at * height;
  await drag.moveTo(Offset(x, y));
  await drag.up();
  await _settle(tester);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 30; i++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Finder _tile(String id) => find.byWidgetPredicate(
  (w) => w is ChatMessageTile && w.message.messageId == id,
);

Future<void> _scrollRowToBottomEdge(WidgetTester tester, String id) async {
  final list = find.byType(CustomScrollView);
  for (var i = 0; i < 20 && _tile(id).evaluate().isEmpty; i++) {
    await tester.drag(list, const Offset(0, 400));
    await _settle(tester);
  }
  expect(_tile(id), findsOneWidget, reason: 'row $id never built');
  final position = tester
      .state<ScrollableState>(
        find.descendant(of: list, matching: find.byType(Scrollable)),
      )
      .position;
  final bottom = tester.getRect(list).bottom - kOpaqueComposerGap;
  final delta = bottom - tester.getBottomLeft(_tile(id)).dy;
  position.jumpTo(
    (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    ),
  );
  await tester.pump();
  await tester.pump();
}

/// Actions with only a VOD to follow.
HistoryActions _vodActions(
  ValueNotifier<({String channel, DateTime time})?> follow,
) => HistoryActions(
  keptDays: () async => const {},
  keepDay: (_, _, _) async {},
  findVod: (_) async => null,
  thumbnails: () async => const {},
  watchVod: (_, _) {},
  follow: follow,
  vodLive: ValueNotifier(false),
);

void main() {
  // Day boundaries follow the archive's end, so a real clock just past
  // midnight leaves the last day empty. Noon, away from DST changes.
  FakeHistory.end = DateTime(2026, 6, 15, 12);

  testWidgets('a VOD replays its chat up to playback, through 48 hours', (
    tester,
  ) async {
    // A row a minute for 50 hours, longer than any VOD.
    final rows = [
      for (var i = 0; i < 3000; i++)
        TwitchMessage(
          login: 'v',
          text: 'vod $i',
          messageId: 'v-$i',
          channel: _ch,
          timestamp: _ListSource.t0.add(Duration(minutes: i)),
        ),
    ];
    DateTime at(int i, [int s = 0]) =>
        rows[i].timestamp.add(Duration(seconds: s));
    final follow = ValueNotifier<({String channel, DateTime time})?>(null);
    addTearDown(follow.dispose);
    await _pumpView(
      tester,
      source: _BlockSource(rows),
      actions: _vodActions(follow),
    );
    await _settle(tester);
    expect(_items(tester).keys, contains('v-2999'), reason: 'opens at newest');

    // Plays from a row 47 hours in, ticking about once a second.
    var t = at(2820, 5);
    follow.value = (channel: _ch, time: t);
    await _settle(tester);
    expect(_items(tester).keys, contains('v-2820'));
    expect(_tile('v-2821'), findsNothing, reason: 'nothing past playback');
    for (var i = 0; i < 70; i++) {
      t = t.add(const Duration(seconds: 1));
      follow.value = (channel: _ch, time: t);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await _settle(tester);
    expect(
      _items(tester).keys,
      contains('v-2821'),
      reason: 'playback reaching a row shows it at the bottom',
    );
    expect(_tile('v-2822'), findsNothing);

    // A seek back loads around the new time.
    t = at(100, 30);
    follow.value = (channel: _ch, time: t);
    await _settle(tester);
    expect(_items(tester).keys, contains('v-100'), reason: 'seek back');
    expect(_tile('v-101'), findsNothing);

    // Scrolled up, the replay holds; back at the bottom it catches up.
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 300));
    await _settle(tester);
    for (var i = 0; i < 40; i++) {
      t = t.add(const Duration(seconds: 1));
      follow.value = (channel: _ch, time: t);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await _settle(tester);
    expect(_tile('v-101'), findsNothing, reason: 'a reader above holds');
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -3000));
    await _settle(tester);
    follow.value = (channel: _ch, time: t.add(const Duration(seconds: 1)));
    await _settle(tester);
    expect(_items(tester).keys, contains('v-101'), reason: 'caught up');

    follow.value = null;
    await _settle(tester);
    expect(
      _items(tester).keys,
      contains('v-2999'),
      reason: 'closing the VOD returns to the newest row',
    );
  });

  testWidgets('live rows: follow pins newest, a paused reader stays still', (
    tester,
  ) async {
    final version = ValueNotifier(0);
    addTearDown(version.dispose);
    final buffer = <TwitchMessage>[];
    var n = 0;
    TwitchMessage row([String? id]) => TwitchMessage(
      login: 'live',
      text: 'live ${n++}',
      messageId: id ?? 'live-$n',
      channel: _ch,
      timestamp: FakeHistory.now.add(Duration(seconds: n)),
    );
    void arrive(int count) {
      for (var i = 0; i < count; i++) {
        buffer.insert(0, row());
      }
      version.value++;
    }

    arrive(30);
    await _pumpView(tester, live: () => buffer, liveVersion: version);
    await _settle(tester);
    final bottom =
        tester.getRect(find.byType(CustomScrollView)).bottom -
        kOpaqueComposerGap;
    expect(
      tester.getBottomLeft(_tile(buffer.first.messageId!)).dy,
      moreOrLessEquals(bottom, epsilon: 1),
      reason: 'the newest live row starts at the bottom',
    );

    arrive(3);
    await tester.pump();
    expect(
      tester.getBottomLeft(_tile(buffer.first.messageId!)).dy,
      moreOrLessEquals(bottom, epsilon: 1),
      reason: 'following keeps the newest row at the bottom',
    );

    await tester.drag(find.byType(CustomScrollView), const Offset(0, 300));
    await _settle(tester);
    // The reader's row: a live row near the middle of the viewport.
    final view = tester.getRect(find.byType(CustomScrollView));
    final at = buffer.indexWhere((m) {
      final f = _tile(m.messageId!);
      return f.evaluate().isNotEmpty &&
          (tester.getCenter(f).dy - view.center.dy).abs() < 40;
    });
    expect(at, greaterThan(0), reason: 'no live row mid-viewport');
    final reading = buffer[at].messageId!;
    final y = tester.getTopLeft(_tile(reading)).dy;
    arrive(3);
    await tester.pump();
    expect(
      tester.getTopLeft(_tile(reading)).dy,
      y,
      reason: 'arrivals below a paused reader moved the row being read',
    );

    // A late row lands just older than the row being read.
    final late = TwitchMessage(
      login: 'live',
      text: 'late one',
      messageId: 'late',
      channel: _ch,
      timestamp: buffer[at + 4].timestamp,
    );
    buffer.insert(at + 4, late);
    version.value++;
    await tester.pump();
    expect(_tile('late'), findsOneWidget);
    expect(
      tester.getTopLeft(_tile(reading)).dy,
      y,
      reason: 'a middle insert moved the row being read',
    );

    await tester.fling(
      find.byType(CustomScrollView),
      const Offset(0, -2000),
      4000,
    );
    await _settle(tester);
    arrive(1);
    await tester.pump();
    expect(
      tester.getBottomLeft(_tile(buffer.first.messageId!)).dy,
      moreOrLessEquals(bottom, epsilon: 1),
      reason: 'resting on the newest row resumes following',
    );

    final list = find.byType(CustomScrollView);
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(tester.getCenter(list)));
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, -300)));
    await _settle(tester);

    final wheelView = tester.getRect(list);
    final wheelReading = buffer.firstWhere((m) {
      final f = _tile(m.messageId!);
      return f.evaluate().isNotEmpty &&
          (tester.getCenter(f).dy - wheelView.center.dy).abs() < 40;
    }).messageId!;
    final wheelY = tester.getTopLeft(_tile(wheelReading)).dy;
    arrive(3);
    await tester.pump();
    expect(
      tester.getTopLeft(_tile(wheelReading)).dy,
      wheelY,
      reason: 'the next arrival snapped a wheel reader back to the newest',
    );
  });

  testWidgets('iOS drag past the newest row overscrolls', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final version = ValueNotifier(0);
    addTearDown(version.dispose);
    final metrics = IslandMetrics()
      ..publish(
        top: 120,
        height: 56,
        footer: 0,
        extra: 0,
        trim: 0,
        footerFor: null,
      );
    final buffer = <TwitchMessage>[
      for (var i = 0; i < 40; i++)
        TwitchMessage(
          login: 'live',
          text: 'live $i',
          messageId: 'live-$i',
          channel: _ch,
          timestamp: FakeHistory.now.add(Duration(seconds: i)),
        ),
    ];
    await _pumpView(
      tester,
      live: () => buffer,
      liveVersion: version,
      metrics: metrics,
    );
    await _settle(tester);
    final scrollable = tester.state<ScrollableState>(
      find.descendant(
        of: find.byType(CustomScrollView),
        matching: find.byType(Scrollable),
      ),
    );
    final p = scrollable.position;
    expect(p.pixels, moreOrLessEquals(p.minScrollExtent, epsilon: 0.5));
    final g = await tester.startGesture(
      tester.getCenter(find.byType(CustomScrollView)),
    );
    await tester.pump();
    await g.moveBy(const Offset(0, -80));
    await tester.pump();
    await g.moveBy(const Offset(0, -120));
    await tester.pump();
    expect(p.pixels, lessThan(p.minScrollExtent), reason: 'no overscroll');
    // The island shrank mid-drag, as a keyboard or footer change does. The
    // shorter leading extent must not pull the bounce back to the edge.
    metrics.publish(
      top: 0,
      height: 0,
      footer: 0,
      extra: 0,
      trim: 0,
      footerFor: null,
    );
    await tester.pump();
    expect(
      p.pixels,
      lessThan(p.minScrollExtent - 1),
      reason: 'the bounce was pinned to the newest edge',
    );
    await g.up();
    await _settle(tester);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('idle offset past the newest row snaps instead of drifting', (
    tester,
  ) async {
    final version = ValueNotifier(0);
    addTearDown(version.dispose);
    final buffer = <TwitchMessage>[
      for (var i = 0; i < 40; i++)
        TwitchMessage(
          login: 'live',
          text: 'live $i',
          messageId: 'live-$i',
          channel: _ch,
          timestamp: FakeHistory.now.add(Duration(seconds: i)),
        ),
    ];
    await _pumpView(tester, live: () => buffer, liveVersion: version);
    await _settle(tester);
    final p = tester
        .state<ScrollableState>(
          find.descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable),
          ),
        )
        .position;
    // Newer rows that laid out shorter than estimated at mount leave the
    // offset past the newest row with no scroll active. The next layout
    // that changes dimensions must pin it, not spring it back.
    p.correctPixels(p.minScrollExtent - 500);
    tester.view.physicalSize = const Size(400, 700);
    await tester.pump();
    expect(
      p.pixels,
      moreOrLessEquals(p.minScrollExtent, epsilon: 0.5),
      reason: 'the offset sprang back from past the newest row',
    );
  });

  testWidgets('a live buffer above the window cap keeps following', (
    tester,
  ) async {
    const limit = 4000;
    final version = ValueNotifier(0);
    addTearDown(version.dispose);
    final buffer = <TwitchMessage>[];
    var n = 0;
    void arrive(int count) {
      for (var i = 0; i < count; i++) {
        n++;
        buffer.insert(
          0,
          TwitchMessage(
            login: 'live',
            text: 'live $n',
            messageId: 'live-$n',
            channel: _ch,
            timestamp: FakeHistory.now.add(Duration(milliseconds: 100 * n)),
          ),
        );
      }
      if (buffer.length > limit) buffer.removeRange(limit, buffer.length);
      version.value++;
    }

    arrive(limit);
    await _pumpView(tester, live: () => buffer, liveVersion: version);
    await _settle(tester);
    // Enough arrivals to re-anchor and trim several times.
    for (var i = 0; i < 200; i++) {
      arrive(10);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await _settle(tester);
    expect(
      tester.getBottomLeft(_tile(buffer.first.messageId!)).dy,
      moreOrLessEquals(
        tester.getRect(find.byType(CustomScrollView)).bottom -
            kOpaqueComposerGap,
        epsilon: 1,
      ),
      reason: 'a trim into the live rows broke the live sync',
    );

    buffer.clear();
    final tiles = _CountingTiles();
    arrive(5);
    await _pumpView(
      tester,
      live: () => buffer,
      liveVersion: version,
      tileCache: {_ch: tiles},
    );
    await _settle(tester);
    // A history restore landing at once, like a busy channel's on startup.
    tiles.built = 0;
    arrive(3000);
    await tester.pump();
    expect(
      tiles.built,
      lessThan(200),
      reason: 'the frame laid out the whole batch to reach the newest row',
    );
    expect(_tile('live-$n'), findsOneWidget, reason: 'newest row not shown');
  });

  testWidgets('repeated archive messages fold', (tester) async {
    await _foldPrefs();
    final at = _ListSource.t0;
    TwitchMessage spam(String id, int seconds) => TwitchMessage(
      login: 'spam',
      text: 'KEKW',
      messageId: id,
      channel: _ch,
      timestamp: at.add(Duration(seconds: seconds)),
    );
    final source = _ListSource([
      TwitchMessage(
        login: 'old',
        text: 'old',
        messageId: 'old',
        channel: _ch,
        timestamp: at,
      ),
      spam('spam-1', 1),
      spam('spam-2', 2),
      spam('spam-3', 3),
    ]);
    await _pumpView(tester, source: source, compact: true);
    await _settle(tester);

    final summary = tester.widget<ChatMessageTile>(_tile('spam-1'));
    expect(summary.repeatCount, 3);
    expect(summary.isSummary, isTrue);
    expect(_tile('spam-2'), findsNothing);
    expect(_tile('spam-3'), findsNothing);
  });

  testWidgets('archive repeat folding follows the window rate', (tester) async {
    SharedPreferences.setMockInitialValues({'compact_repeats': 19.0});
    await Settings.bind();
    addTearDown(() => Settings.compactRepeats.set(0));
    final at = _ListSource.t0;
    TwitchMessage spam(int i) => TwitchMessage(
      login: 'spam',
      text: 'KEKW',
      messageId: 'spam-$i',
      channel: _ch,
      timestamp: at.add(Duration(seconds: i)),
    );
    final source = _ListSource([
      TwitchMessage(
        login: 'old',
        text: 'old',
        messageId: 'old',
        channel: _ch,
        timestamp: at,
      ),
      for (var i = 1; i <= 12; i++) spam(i),
    ]);
    await _pumpView(tester, source: source, compact: true);
    await _settle(tester);

    // Slider 19 is 10 msgs/min; the archive window clears it on its own,
    // with no live tail to ask.
    final summary = tester.widget<ChatMessageTile>(_tile('spam-1'));
    expect(summary.repeatCount, 12);
    expect(_tile('spam-2'), findsNothing);
  });

  testWidgets('repeated live messages fold and expand inline', (tester) async {
    await _foldPrefs();
    final at = _ListSource.t0;
    TwitchMessage spam(String id) => TwitchMessage(
      login: 'spam',
      text: 'KEKW',
      messageId: id,
      channel: _ch,
      timestamp: at,
    );

    final version = ValueNotifier(0);
    addTearDown(version.dispose);
    final live = <TwitchMessage>[spam('spam-1')];
    await _pumpView(
      tester,
      source: _ListSource([
        TwitchMessage(
          login: 'old',
          text: 'old',
          messageId: 'old',
          channel: _ch,
          timestamp: at.subtract(const Duration(minutes: 1)),
        ),
      ]),
      live: () => live,
      liveVersion: version,
      compact: true,
    );
    await _settle(tester);
    live.insert(0, spam('spam-2'));
    version.value++;
    await tester.pump();

    // The pair folds on arrival, so the second row never paints at full size.
    final pair = tester.widget<ChatMessageTile>(_tile('spam-1'));
    expect(pair.repeatCount, 2);
    expect(pair.isSummary, isTrue);
    expect(_tile('spam-2'), findsNothing);

    live.insert(0, spam('spam-3'));
    version.value++;
    await _settle(tester);

    final summary = tester.widget<ChatMessageTile>(_tile('spam-1'));
    expect(summary.repeatCount, 3);
    expect(_tile('spam-2'), findsNothing);
    await tester.tap(_tile('spam-1'));
    await tester.pump();
    await tester.pump();
    expect(_tile('spam-2'), findsOneWidget);
    expect(tester.getSize(_tile('spam-2')).height, greaterThan(0));
    // Expanded, the summary shows who wrote the first copy.
    expect(tester.widget<ChatMessageTile>(_tile('spam-1')).isSummary, isFalse);
    final faded = tester.widget<Opacity>(
      find.ancestor(of: _tile('spam-2'), matching: find.byType(Opacity)).first,
    );
    expect(faded.opacity, 0.6);
  });

  testWidgets('collapsing a pile at the newest follows again', (tester) async {
    await _foldPrefs();
    final at = _ListSource.t0;
    TwitchMessage spam(String id) => TwitchMessage(
      login: 'spam',
      text: 'KEKW',
      messageId: id,
      channel: _ch,
      timestamp: at,
    );
    final version = ValueNotifier(0);
    addTearDown(version.dispose);
    final live = <TwitchMessage>[
      spam('spam-3'),
      spam('spam-2'),
      spam('spam-1'),
    ];
    await _pumpView(
      tester,
      source: _ListSource([
        TwitchMessage(
          login: 'old',
          text: 'old',
          messageId: 'old',
          channel: _ch,
          timestamp: at.subtract(const Duration(minutes: 1)),
        ),
      ]),
      live: () => live,
      liveVersion: version,
      compact: true,
    );
    await _settle(tester);
    final bottom =
        tester.getRect(find.byType(CustomScrollView)).bottom -
        kOpaqueComposerGap;

    await tester.tap(_tile('spam-1'));
    await tester.pump();
    await tester.tap(_tile('spam-1'));
    await tester.pump();
    live.insert(0, spam('spam-4'));
    version.value++;
    await tester.pump();

    expect(
      tester.getBottomLeft(_tile('spam-1')).dy,
      moreOrLessEquals(bottom, epsilon: 1),
      reason: 'collapsing the pile left following off',
    );
  });

  testWidgets('own messages never join a pile', (tester) async {
    await _foldPrefs();
    final at = _ListSource.t0;
    TwitchMessage own(String id) => TwitchMessage(
      login: 'me',
      text: 'KEKW',
      messageId: id,
      channel: _ch,
      timestamp: at,
    );

    final version = ValueNotifier(0);
    addTearDown(version.dispose);
    final live = <TwitchMessage>[own('own-1')];
    await _pumpView(
      tester,
      source: _ListSource([
        TwitchMessage(
          login: 'old',
          text: 'old',
          messageId: 'old',
          channel: _ch,
          timestamp: at.subtract(const Duration(minutes: 1)),
        ),
      ]),
      live: () => live,
      liveVersion: version,
      compact: true,
      ownLogin: () => 'me',
    );
    await _settle(tester);
    live.insert(0, own('own-2'));
    version.value++;
    await tester.pump();
    live.insert(0, own('own-3'));
    version.value++;
    await _settle(tester);

    expect(_tile('own-1'), findsOneWidget);
    expect(
      find.byWidgetPredicate((w) => w is ChatMessageTile && w.isSummary),
      findsNothing,
    );
  });

  testWidgets('a drag held at the bottom while rows arrive keeps following', (
    tester,
  ) async {
    final version = ValueNotifier(0);
    addTearDown(version.dispose);
    final buffer = <TwitchMessage>[];
    var n = 0;
    void arrive() {
      n++;
      buffer.insert(
        0,
        TwitchMessage(
          login: 'live',
          text: 'live $n',
          messageId: 'live-$n',
          channel: _ch,
          timestamp: FakeHistory.now.add(Duration(seconds: n)),
        ),
      );
      version.value++;
    }

    for (var i = 0; i < 60; i++) {
      arrive();
    }
    await _pumpView(tester, live: () => buffer, liveVersion: version);
    await _settle(tester);
    final list = find.byType(CustomScrollView);
    final g = await tester.startGesture(tester.getCenter(list));
    for (var i = 0; i < 10; i++) {
      await g.moveBy(const Offset(0, 40));
      await tester.pump(const Duration(milliseconds: 16));
    }
    for (var i = 0; i < 20; i++) {
      await g.moveBy(const Offset(0, -40));
      await tester.pump(const Duration(milliseconds: 16));
    }
    for (var i = 0; i < 3; i++) {
      arrive();
      await tester.pump(const Duration(milliseconds: 100));
    }
    await g.up();
    await _settle(tester);
    arrive();
    await tester.pump();
    expect(
      tester.getBottomLeft(_tile(buffer.first.messageId!)).dy,
      moreOrLessEquals(
        tester.getRect(list).bottom - kOpaqueComposerGap,
        epsilon: 1,
      ),
      reason: 'released at the bottom but stopped following',
    );
  });

  testWidgets('scrolling down from history reattaches the live rows', (
    tester,
  ) async {
    final version = ValueNotifier(0);
    addTearDown(version.dispose);
    final buffer = [
      for (var i = 20; i > 0; i--)
        TwitchMessage(
          login: 'live',
          text: 'live $i',
          messageId: 'live-$i',
          channel: _ch,
          timestamp: FakeHistory.now.add(Duration(seconds: i)),
        ),
    ];
    await _pumpView(tester, live: () => buffer, liveVersion: version);
    await tester.tap(find.text('1d'));
    await _settle(tester);
    expect(_tile('live-20'), findsNothing);
    final list = find.byType(CustomScrollView);
    for (var i = 0; i < 30 && _tile('live-20').evaluate().isEmpty; i++) {
      await tester.fling(list, const Offset(0, -600), 6000);
      await _settle(tester);
    }
    expect(
      _tile('live-20'),
      findsOneWidget,
      reason: 'the newest live row never came back',
    );
    buffer.insert(
      0,
      TwitchMessage(
        login: 'live',
        text: 'live 21',
        messageId: 'live-21',
        channel: _ch,
        timestamp: FakeHistory.now.add(const Duration(seconds: 21)),
      ),
    );
    version.value++;
    await tester.pump();
    expect(
      tester.getBottomLeft(_tile('live-21')).dy,
      moreOrLessEquals(
        tester.getRect(list).bottom - kOpaqueComposerGap,
        epsilon: 1,
      ),
      reason: 'resting on the reattached tail follows new rows',
    );
  });

  testWidgets('scroll past the oldest row after a day jump to the top', (
    tester,
  ) async {
    final calendar = ValueNotifier(false);
    addTearDown(calendar.dispose);
    // A fresh archive has no rail at first; a later calendar builds it.
    await _pumpView(
      tester,
      source: _EmptyFirstRail(_ch),
      calendarRequest: calendar,
    );
    final list = find.byType(CustomScrollView);
    await _openDays(tester, calendar);
    expect(_daysOpen(tester), isFalse, reason: 'days opened with no rail');
    await _openDays(tester, calendar);
    expect(_daysOpen(tester), isTrue, reason: 'the rail never rebuilt');
    // A tap on the dimmed list closes the days without moving it.
    final before = _items(tester).keys;
    await tester.tapAt(tester.getRect(list).topLeft + const Offset(40, 300));
    await _settle(tester);
    expect(_daysOpen(tester), isFalse, reason: 'the tap left the days open');
    expect(_items(tester).keys, before, reason: 'closing the days jumped');
    // The oldest row is the first day's.
    await _openDays(tester, calendar);
    await _pickDay(tester, 0, 0);
    expect(
      _items(tester).keys,
      contains('$_ch-0'),
      reason: 'the jump must land on the oldest row',
    );
    final top = tester.getRect(list).top + _inset;
    expect(
      _items(tester).top,
      moreOrLessEquals(top, epsilon: 1),
      reason: 'the jump to the top over- or undershot',
    );
    // Dragging further toward older rows must not reveal empty space.
    for (var i = 0; i < 4; i++) {
      await tester.drag(list, const Offset(0, 700));
      await _settle(tester);
    }
    final it = _items(tester);
    expect(
      it.top,
      lessThanOrEqualTo(_inset + 1),
      reason: 'scrolled past the oldest row into empty space',
    );
    // From the top, the last day jumps back through every day between.
    await _openDays(tester, calendar);
    final last = tester
        .widget<HistoryDays>(find.byType(HistoryDays))
        .rail
        .days
        .last;
    await _pickDay(tester, -1, 0);
    final shown = _items(
      tester,
    ).keys.map((k) => FakeHistory.timeOf(_ch, int.parse(k.split('-').last)));
    expect(
      shown.any((t) => !t.isBefore(last.start)),
      isTrue,
      reason: 'the jump missed the last day',
    );
  });

  testWidgets('a late clear fades held rows in its range, by its chatter', (
    tester,
  ) async {
    TwitchMessage row(int i, String login) => TwitchMessage(
      login: login,
      text: '$login $i',
      messageId: 'c$i',
      channel: _ch,
      timestamp: _ListSource.t0.add(Duration(minutes: i)),
    );
    final source = _ListSource([
      for (var i = 0; i < 12; i++) row(i, i.isEven ? 'spam' : 'fine'),
    ]);
    await _pumpView(tester, source: source);
    await _settle(tester);
    source.clear((
      login: 'spam',
      from: _ListSource.t0.add(const Duration(minutes: 4)),
      to: _ListSource.t0.add(const Duration(minutes: 8)),
    ));
    await tester.pump();
    expect(
      {
        for (final r in source.rows)
          if (r.deleted) r.messageId,
      },
      {'c4', 'c6', 'c8'},
      reason: 'only the chatter\'s rows inside the range fade',
    );
    expect(
      tester.widget<ChatMessageTile>(_tile('c6')).message.deleted,
      isTrue,
      reason: 'the visible tile kept its old look',
    );
  });

  testWidgets('a late stream marker keeps the reading row still', (
    tester,
  ) async {
    final at = _ListSource.t0;
    final rows = [
      for (var i = 0; i < 100; i++)
        TwitchMessage(
          login: 'reader',
          text: 'row $i',
          messageId: 'row-$i',
          channel: _ch,
          timestamp: at.add(Duration(minutes: i)),
        ),
    ];
    final source = _ListSource(rows);
    await _pumpView(tester, source: source);
    await _scrollRowToBottomEdge(tester, 'row-60');
    final before = tester.getTopLeft(_tile('row-60')).dy;

    source.streamList = [
      HistoryStream(
        id: 'late',
        start: rows[60].timestamp.subtract(const Duration(seconds: 1)),
        end: rows[80].timestamp,
        title: 'Speedrun',
        game: 'Zelda',
        live: false,
      ),
    ];
    source.streamsChanged();
    await _settle(tester);

    expect(find.textContaining('Speedrun'), findsOneWidget);
    expect(
      tester.getTopLeft(_tile('row-60')).dy,
      moreOrLessEquals(before, epsilon: 0.5),
      reason: 'the late marker moved the row at the reading edge',
    );
  });

  testWidgets(
    'a clear that unfolds a repeat pile keeps the reading row still',
    (tester) async {
      await _foldPrefs();
      final at = _ListSource.t0;
      final rows = <TwitchMessage>[
        for (var i = 0; i < 100; i++)
          TwitchMessage(
            login: 'reader',
            text: 'row $i',
            messageId: i == 61 ? 'sentinel' : 'row-$i',
            channel: _ch,
            timestamp: at.add(Duration(minutes: i)),
          ),
      ];
      for (var i = 0; i < 3; i++) {
        rows[58 + i] = TwitchMessage(
          login: 'spam',
          text: 'KEKW',
          messageId: 'spam-$i',
          channel: _ch,
          timestamp: at.add(const Duration(minutes: 58)),
        );
      }
      final source = _ListSource(rows);
      await _pumpView(tester, source: source, compact: true);
      await _scrollRowToBottomEdge(tester, 'sentinel');
      expect(
        _tile('spam-2'),
        findsNothing,
        reason: 'the pile started expanded',
      );
      final before = tester.getTopLeft(_tile('sentinel')).dy;

      source.clear((
        login: 'spam',
        from: rows[58].timestamp,
        to: rows[60].timestamp,
      ));
      await _settle(tester);

      expect(
        _tile('spam-2'),
        findsOneWidget,
        reason: 'the clear did not unfold',
      );
      expect(
        tester.getTopLeft(_tile('sentinel')).dy,
        moreOrLessEquals(before, epsilon: 0.5),
        reason: 'unfolding the pile moved the row at the reading edge',
      );
    },
  );

  testWidgets('a stream that reopens drops its stale end marker', (
    tester,
  ) async {
    final source = _ListSource.small(10);
    final t0 = _ListSource.t0;
    HistoryStream stream({required bool live}) => HistoryStream(
      id: 's1',
      start: t0.add(const Duration(minutes: 45)),
      end: live ? source.now() : t0.add(const Duration(minutes: 135)),
      title: 'Speedrun',
      game: 'Zelda',
      live: live,
    );
    source.streamList = [stream(live: false)];
    await _pumpView(tester, source: source);
    await _settle(tester);
    expect(find.textContaining('Stream ended'), findsOneWidget);
    source.streamList = [stream(live: true)];
    source.streamsChanged();
    await _settle(tester);
    expect(
      find.textContaining('Stream ended'),
      findsNothing,
      reason: 'the page kept the end the archive took back',
    );
    expect(find.textContaining('Speedrun'), findsOneWidget);
  });

  testWidgets('a gap note held by the archive and the buffer shows once', (
    tester,
  ) async {
    final source = _ListSource.small(6);
    final at = source.rows[3].timestamp.subtract(
      const Duration(milliseconds: 1),
    );
    TwitchMessage note() => TwitchMessage(
      login: '',
      text: 'History: Not all messages retrieved',
      isSystem: true,
      messageId: '${Messages.historyGapIdPrefix}${at.millisecondsSinceEpoch}',
      channel: _ch,
      timestamp: at,
    );
    source.rows.insert(3, note());
    // The live buffer, newest first, still holds its own copy.
    final buffer = [
      for (final r in source.rows.reversed)
        if (r.isSystem) note() else r,
    ];
    await _pumpView(tester, source: source, live: () => buffer);
    await _settle(tester);
    expect(find.textContaining('Not all messages retrieved'), findsOneWidget);
  });

  // Search flashed on a big archive: its list opened on the buffer's few
  // matches, then read the archive's behind them, though search had already
  // waited for those.
  testWidgets('a list that waited for its source opens on its rows', (
    tester,
  ) async {
    final source = _OlderCounting(_ListSource.small(6).rows);
    final buffer = source.rows.reversed.take(2).toList();
    await _pumpView(
      tester,
      source: source,
      live: () => buffer,
      liveFirst: false,
    );
    expect(find.textContaining('small 0'), findsOneWidget);
    // Paging past the oldest row is fine. Reading behind the buffer's
    // matches is the slow query search already ran.
    final oldest = source.rows.first.timestamp;
    expect(
      source.olderFrom.where((t) => t.isAfter(oldest)),
      isEmpty,
      reason: 'opened on the newest rows',
    );

    final first = _ListSource.small(6);
    await _pumpView(
      tester,
      source: first,
      liveFirst: false,
      newestRows: first.rows,
      settle: false,
    );
    expect(find.textContaining('small 5'), findsOneWidget);
    // Search jumped a frame after settling: its first frame sat below the
    // bottom gap that the newest row rests on.
    final frame = tester.getRect(find.textContaining('small 5'));
    await tester.pump();
    expect(tester.getRect(find.textContaining('small 5')), frame);
  });

  testWidgets('switching channels comes back at the bottom, no button', (
    tester,
  ) async {
    FakeHistory.loadDelay = Duration.zero;
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final em = EmoteManager();
    addTearDown(em.dispose);
    final builder = MessageBuilder(
      emoteSource: em,
      badgeService: TwitchBadgeService(),
      thirdPartyBadgeService: ThirdPartyBadgeService(),
      onShowEmoteSheet: (_) {},
    );
    const channels = [FakeHistory.testChannel, FakeHistory.denseChannel];
    final page = ValueNotifier(0);
    addTearDown(page.dispose);
    final versions = [ValueNotifier(0), ValueNotifier(0)];
    final atBottom = [ValueNotifier(true), ValueNotifier(true)];
    final flashes = [0, 0];
    for (var i = 0; i < 2; i++) {
      addTearDown(versions[i].dispose);
      addTearDown(atBottom[i].dispose);
      atBottom[i].addListener(() {
        if (!atBottom[i].value) flashes[i]++;
      });
    }
    // Each channel's buffer, newest first, capped like the kernel's.
    final buffers = [<TwitchMessage>[], <TwitchMessage>[]];
    var n = 0;
    void arrive(int i, int count) {
      for (var k = 0; k < count; k++) {
        n++;
        buffers[i].insert(
          0,
          TwitchMessage(
            login: 'live',
            text: 'live $n',
            messageId: 'live-$n',
            channel: channels[i],
            timestamp: FakeHistory.now.add(Duration(seconds: n)),
          ),
        );
      }
      if (buffers[i].length > 50) buffers[i].removeRange(50, buffers[i].length);
      versions[i].value++;
    }

    arrive(0, 20);
    arrive(1, 20);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: PageView(
            onPageChanged: (i) => page.value = i,
            children: [
              for (var i = 0; i < 2; i++)
                ValueListenableBuilder<int>(
                  valueListenable: page,
                  // Like the app, only the active page follows its buffer.
                  builder: (_, active, _) => HistoryView(
                    key: ValueKey(channels[i]),
                    channel: channels[i],
                    source: FakeHistorySource(channels[i]),
                    rows: ChatRows(
                      channel: channels[i],
                      messageBuilder: builder,
                      onShowUserProfile: (_, _, _, {displayName}) {},
                    ),
                    atBottomNotifier: atBottom[i],
                    live: () => buffers[i],
                    liveVersion: active == i ? versions[i] : null,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    await _settle(tester);
    ScrollPosition posOf(int i) => tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byKey(ValueKey(channels[i])),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    for (var round = 0; round < 3; round++) {
      final from = round.isEven ? 0 : 1;
      final to = 1 - from;
      await tester.fling(
        find.byType(PageView),
        Offset(from == 0 ? -300 : 300, 0),
        2000,
      );
      await _settle(tester);
      // The page left behind keeps getting chat, past its whole buffer.
      arrive(from, 80);
      arrive(to, 3);
      await _settle(tester);
      final pos = posOf(to);
      expect(
        pos.pixels,
        moreOrLessEquals(pos.minScrollExtent, epsilon: 0.5),
        reason: 'round $round: landed above the bottom of ${channels[to]}',
      );
      expect(atBottom[to].value, isTrue, reason: 'round $round: button shows');
    }
    expect(flashes, [0, 0], reason: 'the button flashed during a switch');
  });

  testWidgets('a quiet inactive page has rows before first focus', (
    tester,
  ) async {
    final source = _ListSource.small(6);
    final active = ValueNotifier(false);
    addTearDown(active.dispose);
    await _pumpView(
      tester,
      source: source,
      live: () => const [],
      activeListenable: active,
    );

    expect(
      _tile('small-5'),
      findsOneWidget,
      reason: 'the first focused frame must not paint an empty page',
    );
    expect(source.newestReads, 1);
    expect(source.streamReads, 0, reason: 'an offstage page read streams');

    active.value = true;
    await _settle(tester);

    expect(_tile('small-5'), findsOneWidget);
    expect(source.streamReads, 1);
  });

  testWidgets('an inactive live page skips archive reads until focused', (
    tester,
  ) async {
    final source = _ListSource.small(6);
    final liveRows = source.rows.reversed.take(2).toList();
    final active = ValueNotifier(false);
    addTearDown(active.dispose);
    await _pumpView(
      tester,
      source: source,
      live: () => liveRows,
      activeListenable: active,
    );

    expect(_tile('small-5'), findsOneWidget, reason: 'live rows paint at once');
    expect(source.newestReads, 0, reason: 'an offstage page read the archive');
    expect(source.streamReads, 0, reason: 'an offstage page read streams');

    active.value = true;
    await _settle(tester);

    expect(source.streamReads, 1);
  });

  testWidgets('a jump request shows that message, on open or later', (
    tester,
  ) async {
    final jump = ValueNotifier<DateTime?>(FakeHistory.timeOf(_ch, 1000));
    addTearDown(jump.dispose);
    await _pumpView(tester, jumpRequest: jump);
    await _settle(tester);
    expect(_items(tester).keys, contains('$_ch-1000'), reason: 'on open');
    expect(jump.value, isNull, reason: 'the request is consumed');
    jump.value = FakeHistory.timeOf(_ch, 200);
    await _settle(tester);
    expect(_items(tester).keys, contains('$_ch-200'), reason: 'while open');
    expect(jump.value, isNull);

    final waiting = ValueNotifier<DateTime?>(FakeHistory.timeOf(_ch, 200));
    final active = ValueNotifier(false);
    addTearDown(waiting.dispose);
    addTearDown(active.dispose);
    await _pumpView(tester, jumpRequest: waiting, activeListenable: active);
    expect(
      _items(tester).keys,
      isNot(contains('$_ch-200')),
      reason: 'an offstage page cannot place the target',
    );
    expect(waiting.value, isNotNull, reason: 'the request waits');

    active.value = true;
    await tester.pump();
    await _settle(tester);

    expect(_items(tester).keys, contains('$_ch-200'));
    expect(waiting.value, isNull);
  });

  testWidgets('a jump just past a block start keeps the rows above it', (
    tester,
  ) async {
    // Reads come in 256-row blocks like the archive's, and a read for older
    // rows includes its own time. The jump's first look above the loaded
    // block found only that block's first row and took it for the oldest.
    final rows = [
      for (var i = 0; i < 1000; i++)
        TwitchMessage(
          login: 'b',
          text: 'block row $i',
          messageId: 'b-$i',
          channel: _ch,
          timestamp: _ListSource.t0.add(Duration(minutes: i)),
        ),
    ];
    final jump = ValueNotifier<DateTime?>(rows[266].timestamp);
    addTearDown(jump.dispose);
    await _pumpView(tester, source: _BlockSource(rows), jumpRequest: jump);
    await _settle(tester);
    expect(_items(tester).keys, contains('b-266'));
    final list = find.byType(CustomScrollView);
    for (var i = 0; i < 6; i++) {
      await tester.drag(list, const Offset(0, 700));
      await _settle(tester);
    }
    final above = _items(
      tester,
    ).keys.any((k) => int.parse(k.split('-').last) < 256);
    expect(above, isTrue, reason: 'the rows above the block were lost');
  });

  testWidgets('a re-anchor moves visible rows instead of rebuilding them', (
    tester,
  ) async {
    await _pumpView(tester);
    final pos = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    Map<String, (Element, double)> visible() => {
      for (final e in find.byType(RowGate).evaluate())
        if (e.widget.key case ValueKey<String>(
          :final value,
        ) when (e.renderObject! as RenderBox).attached)
          value: (e, tester.getTopLeft(find.byWidget(e.widget)).dy),
    };
    final gesture = await tester.startGesture(const Offset(200, 400));
    var reanchored = false;
    for (var i = 0; i < 2000 && !reanchored; i++) {
      final before = visible();
      final px = pos.pixels;
      await gesture.moveBy(const Offset(0, 30));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      if (pos.pixels > px - 1000) continue;
      // The correction landed; the next layout applies the new anchor.
      reanchored = true;
      await tester.pump(const Duration(milliseconds: 16));
      final after = visible();
      final both = before.keys.where(after.containsKey).toList();
      expect(both, isNotEmpty);
      for (final k in both) {
        expect(
          identical(after[k]!.$1, before[k]!.$1),
          isTrue,
          reason: 'row $k was rebuilt by the re-anchor',
        );
        expect(
          after[k]!.$2,
          moreOrLessEquals(before[k]!.$2 + 30, epsilon: 0.5),
          reason: 'row $k moved on screen',
        );
      }
    }
    await gesture.up();
    expect(reanchored, isTrue, reason: 'the drag never re-anchored');
  });

  testWidgets('repeat jump does nothing when its window is loaded', (
    tester,
  ) async {
    await _pumpView(tester);
    await tester.tap(find.text('7d'));
    await _settle(tester);
    final list = find.byType(CustomScrollView);
    final row = find.byType(ChatMessageTile).first;
    final key = tester.widget<ChatMessageTile>(row).message.messageId!;
    final target = find.byWidgetPredicate(
      (w) => w is ChatMessageTile && w.message.messageId == key,
    );
    final landed = tester.getTopLeft(target).dy;
    // A second jump targets the same anchor and window.
    await tester.drag(list, const Offset(0, -200));
    await _settle(tester);
    expect(tester.getTopLeft(target).dy, isNot(landed));
    await tester.tap(find.text('7d'));
    await _settle(tester);
    expect(
      tester.getTopLeft(target).dy,
      landed,
      reason: 'the second jump left the list where it was',
    );
  });

  testWidgets('a scrolled page returns to its reading position', (
    tester,
  ) async {
    FakeHistory.loadDelay = Duration.zero;
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final em = EmoteManager();
    addTearDown(em.dispose);
    final builder = MessageBuilder(
      emoteSource: em,
      badgeService: TwitchBadgeService(),
      thirdPartyBadgeService: ThirdPartyBadgeService(),
      onShowEmoteSheet: (_) {},
    );
    final show = ValueNotifier(true);
    addTearDown(show.dispose);
    Widget view() => HistoryView(
      channel: _ch,
      storageId: 'test:page',
      source: FakeHistorySource(_ch),
      rows: ChatRows(
        channel: _ch,
        messageBuilder: builder,
        onShowUserProfile: (_, _, _, {displayName}) {},
      ),
      topPadding: _inset,
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ValueListenableBuilder(
            valueListenable: show,
            builder: (_, visible, _) =>
                visible ? view() : const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    await tester.pump();

    final list = find.byType(CustomScrollView);
    final p = tester
        .state<ScrollableState>(
          find.descendant(of: list, matching: find.byType(Scrollable)),
        )
        .position;
    await tester.drag(list, const Offset(0, 600));
    await _settle(tester);
    expect(p.pixels, greaterThan(p.minScrollExtent));
    final before = _items(tester).keys;

    show.value = false;
    await tester.pump();
    show.value = true;
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    await tester.pump();

    final p2 = tester
        .state<ScrollableState>(
          find.descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable),
          ),
        )
        .position;
    final after = _items(tester).keys;
    expect(
      after.intersection(before).length,
      greaterThanOrEqualTo(before.length ~/ 2),
      reason:
          'restore landed on different rows '
          '(before=$before, after=$after, pixels=${p2.pixels})',
    );

    final at = _ListSource.t0;
    final archive = [
      for (var i = 0; i < 40; i++)
        TwitchMessage(
          login: 'archived',
          text: 'h$i',
          messageId: 'h$i',
          channel: _ch,
          timestamp: at.add(Duration(seconds: i)),
        ),
    ];
    final liveRows = [
      for (var i = 0; i < 10; i++)
        TwitchMessage(
          login: 'live',
          text: 'l$i',
          messageId: 'live-$i',
          channel: _ch,
          timestamp: at.add(Duration(seconds: 100 + i)),
        ),
    ];
    final version = ValueNotifier(0);
    addTearDown(version.dispose);
    final atBottom = ValueNotifier(true);
    addTearDown(atBottom.dispose);
    show.value = true;
    final source = _ListSource(archive);
    Widget liveView() => HistoryView(
      channel: _ch,
      storageId: 'test:live-restore',
      source: source,
      live: () => liveRows,
      liveVersion: version,
      atBottomNotifier: atBottom,
      rows: ChatRows(
        channel: _ch,
        messageBuilder: builder,
        onShowUserProfile: (_, _, _, {displayName}) {},
      ),
      topPadding: _inset,
    );
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ValueListenableBuilder(
            valueListenable: show,
            builder: (_, visible, _) =>
                visible ? liveView() : const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    await tester.pump();

    // Scroll into the live rows, whose times the source does not hold.
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 120));
    await _settle(tester);

    show.value = false;
    await tester.pump();
    show.value = true;
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    await tester.pump();

    expect(_tile('live-9'), findsOneWidget);
    expect(atBottom.value, isTrue);
  });

  testWidgets('a kept list survives a tab switch without requerying', (
    WidgetTester tester,
  ) async {
    FakeHistory.loadDelay = Duration.zero;
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final em = EmoteManager();
    addTearDown(em.dispose);
    final builder = MessageBuilder(
      emoteSource: em,
      badgeService: TwitchBadgeService(),
      thirdPartyBadgeService: ThirdPartyBadgeService(),
      onShowEmoteSheet: (_) {},
    );
    final source = _ListSource.small(4);
    Widget page(bool keepAlive) => HistoryView(
      channel: _ch,
      source: source,
      keepAlive: keepAlive,
      rows: ChatRows(
        channel: _ch,
        messageBuilder: builder,
        onShowUserProfile: (_, _, _, {displayName}) {},
      ),
      topPadding: 0,
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: DefaultTabController(
          length: 2,
          child: Scaffold(
            appBar: TabBar(
              tabs: const [
                Tab(text: 'one'),
                Tab(text: 'two'),
              ],
            ),
            body: TabBarView(
              children: [
                page(true),
                const Center(child: Text('other')),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    await tester.pump();
    expect(source.newestReads, 1);

    await tester.tap(find.text('two'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('one'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      source.newestReads,
      1,
      reason: 'a kept list requeries the archive on return',
    );
  });
}
