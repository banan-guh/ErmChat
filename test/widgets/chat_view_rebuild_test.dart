import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/third_party_badge_service.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/widgets/chat_view.dart';
import 'package:ermchat/widgets/message_builder.dart';
import 'package:ermchat/widgets/row_gate.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

TwitchMessage _msg(int i) =>
    TwitchMessage(login: 'user$i', text: 'message $i', channel: 'test', messageId: 'msg-$i', userId: 'u$i');

MessageBuilder _builder(EmoteManager em) => MessageBuilder(
  emoteSource: em,
  badgeService: TwitchBadgeService(),
  thirdPartyBadgeService: ThirdPartyBadgeService(),
  onShowEmoteSheet: (_) {},
);

Widget _view({
  required String channel,
  required List<TwitchMessage> messages,
  required Map<String, Map<String?, Widget>>? tileCache,
  required ValueNotifier<bool> atBottom,
  required ValueNotifier<int> messageNotifier,
  required ScrollController controller,
  required MessageBuilder builder,
}) => ChatView(
  channel: channel,
  messages: messages,
  tileCache: tileCache,
  atBottomNotifier: atBottom,
  messageNotifier: messageNotifier,
  scrollController: controller,
  messageBuilder: builder,
  onShowUserProfile: (_, _, _, {displayName}) {},
);

void main() {
  testWidgets('appending a message does not rebuild mounted rows', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    final em = EmoteManager();
    addTearDown(em.dispose);
    final builder = _builder(em);
    final messages = <TwitchMessage>[for (var i = 20; i > 0; i--) _msg(i)];
    final messageNotifier = ValueNotifier(0);
    final atBottom = ValueNotifier(true);
    final controller = ScrollController();
    final tileCache = <String, Map<String?, Widget>>{};
    addTearDown(controller.dispose);
    addTearDown(messageNotifier.dispose);
    addTearDown(atBottom.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: _view(
            channel: 'test',
            messages: messages,
            tileCache: tileCache,
            atBottom: atBottom,
            messageNotifier: messageNotifier,
            controller: controller,
            builder: builder,
          ),
        ),
      ),
    );
    await tester.pump();

    final before = tester.widget<RowGate>(find.byKey(const ValueKey('msg-20')));
    messages.insert(0, _msg(21));
    messageNotifier.value++;
    await tester.pump();

    final after = tester.widget<RowGate>(find.byKey(const ValueKey('msg-20')));
    expect(identical(after, before), isTrue, reason: 'appending a message must not rebuild mounted rows');
  });

  testWidgets('cache-less rows still render by key', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    final em = EmoteManager();
    addTearDown(em.dispose);
    final builder = _builder(em);
    final messages = <TwitchMessage>[for (var i = 20; i > 0; i--) _msg(i)];
    final messageNotifier = ValueNotifier(0);
    final atBottom = ValueNotifier(true);
    final controller = ScrollController();
    addTearDown(controller.dispose);
    addTearDown(messageNotifier.dispose);
    addTearDown(atBottom.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: _view(
            channel: 'test',
            messages: messages,
            tileCache: null,
            atBottom: atBottom,
            messageNotifier: messageNotifier,
            controller: controller,
            builder: builder,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('msg-20')), findsOneWidget);
    messages.insert(0, _msg(21));
    messageNotifier.value++;
    await tester.pump();

    // Cache-less rows rebuild per tick by design; they just must render.
    expect(find.byKey(const ValueKey('msg-20')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('msg-21')),
      findsOneWidget,
      reason: 'the new row must render without a tile cache',
    );
  });

  testWidgets('newest row survives past the tile cap', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    final em = EmoteManager();
    addTearDown(em.dispose);
    final builder = _builder(em);
    final messages = <TwitchMessage>[for (var i = 20; i > 0; i--) _msg(i)];
    final messageNotifier = ValueNotifier(0);
    final atBottom = ValueNotifier(true);
    final controller = ScrollController();
    final tileCache = <String, Map<String?, Widget>>{};
    addTearDown(controller.dispose);
    addTearDown(messageNotifier.dispose);
    addTearDown(atBottom.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: _view(
            channel: 'test',
            messages: messages,
            tileCache: tileCache,
            atBottom: atBottom,
            messageNotifier: messageNotifier,
            controller: controller,
            builder: builder,
          ),
        ),
      ),
    );
    await tester.pump();

    for (var n = 0; n < 320; n++) {
      messages.insert(0, _msg(1000 + n));
      messageNotifier.value++;
      await tester.pump();
    }

    final cache = tileCache['test']!;
    expect(cache.length, lessThanOrEqualTo(300), reason: 'tile cache is capped at 300 entries');
    expect(
      find.byKey(const ValueKey('msg-1319')),
      findsOneWidget,
      reason: 'eviction must never drop the visible newest row',
    );
  });

  testWidgets('one channel append leaves the other view alone', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    final em = EmoteManager();
    addTearDown(em.dispose);
    final builder = _builder(em);
    final messagesA = <TwitchMessage>[for (var i = 20; i > 0; i--) _msg(i)];
    final messagesB = <TwitchMessage>[
      for (var i = 20; i > 0; i--)
        TwitchMessage(login: 'b$i', text: 'b $i', channel: 'b', messageId: 'b-$i', userId: 'u$i'),
    ];
    final notifierA = ValueNotifier(0);
    final notifierB = ValueNotifier(0);
    final atBottomA = ValueNotifier(true);
    final atBottomB = ValueNotifier(true);
    final controllerA = ScrollController();
    final controllerB = ScrollController();
    final cacheA = <String, Map<String?, Widget>>{};
    final cacheB = <String, Map<String?, Widget>>{};
    addTearDown(notifierA.dispose);
    addTearDown(notifierB.dispose);
    addTearDown(atBottomA.dispose);
    addTearDown(atBottomB.dispose);
    addTearDown(controllerA.dispose);
    addTearDown(controllerB.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              Expanded(
                child: _view(
                  channel: 'a',
                  messages: messagesA,
                  tileCache: cacheA,
                  atBottom: atBottomA,
                  messageNotifier: notifierA,
                  controller: controllerA,
                  builder: builder,
                ),
              ),
              Expanded(
                child: _view(
                  channel: 'b',
                  messages: messagesB,
                  tileCache: cacheB,
                  atBottom: atBottomB,
                  messageNotifier: notifierB,
                  controller: controllerB,
                  builder: builder,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    final beforeB = tester.widget<RowGate>(find.byKey(const ValueKey('b-20')));
    messagesA.insert(0, _msg(21));
    notifierA.value++;
    await tester.pump();

    final afterB = tester.widget<RowGate>(find.byKey(const ValueKey('b-20')));
    expect(identical(afterB, beforeB), isTrue, reason: 'appending in one view must not rebuild the other view');
  });
}
