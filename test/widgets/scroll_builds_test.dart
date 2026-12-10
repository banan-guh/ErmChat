import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/third_party_badge_service.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/widgets/chat_view.dart';
import 'package:ermchat/widgets/message_builder.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

TwitchMessage _msg(int i) => TwitchMessage(
  login: 'user$i',
  text: (i % 4 == 0)
      ? 'message number $i with a body long enough to wrap across more than '
            'one line in a narrow phone viewport so row heights vary'
      : 'message number $i',
  channel: 'test',
  messageId: 'msg-$i',
  userId: 'u$i',
);

/// Rebuild counts by widget runtime type, reset per frame.
final Map<String, int> _builds = {};

void _startCounting() {
  _builds.clear();
  debugOnRebuildDirtyWidget = (element, _) {
    final name = element.widget.runtimeType.toString();
    _builds[name] = (_builds[name] ?? 0) + 1;
  };
}

void _stopCounting() {
  debugOnRebuildDirtyWidget = null;
}

Future<void> _pumpChat(
  WidgetTester tester,
  List<TwitchMessage> messages,
  ValueNotifier<int> notifier,
  ScrollController controller,
) async {
  final em = EmoteManager();
  addTearDown(em.dispose);
  addTearDown(controller.dispose);
  addTearDown(notifier.dispose);
  final builder = MessageBuilder(
    emoteSource: em,
    badgeService: TwitchBadgeService(),
    thirdPartyBadgeService: ThirdPartyBadgeService(),
    onShowEmoteSheet: (_) {},
  );
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ChatView(
          channel: 'test',
          messages: messages,
          atBottomNotifier: ValueNotifier(true),
          messageNotifier: notifier,
          scrollController: controller,
          messageBuilder: builder,
          onShowUserProfile: (_, _, _, {displayName}) {},
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('chat scroll builds per tick', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final messages = [for (var i = 200; i >= 1; i--) _msg(i)];
    final notifier = ValueNotifier<int>(0);
    final controller = ScrollController();
    await _pumpChat(tester, messages, notifier, controller);

    final center = tester.getCenter(find.byType(CustomScrollView));
    final gesture = await tester.startGesture(center);
    await gesture.moveBy(const Offset(0, 4));
    await tester.pump();

    _startCounting();
    for (var tick = 0; tick < 30; tick++) {
      await gesture.moveBy(const Offset(0, 12));
      await tester.pump();
    }
    _stopCounting();
    await gesture.up();
    await tester.pumpAndSettle();

    final sorted = _builds.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    final total = _builds.entries.fold<int>(0, (n, e) => n + e.value);
    // ignore: avoid_print
    print('total rebuilds across 30 ticks: $sorted');
    expect(controller.offset, greaterThan(0));
    expect(total / 30, lessThan(15), reason: 'chat scroll must not rebuild a large subtree per tick');
  });
}
