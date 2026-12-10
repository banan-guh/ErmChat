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

void main() {
  testWidgets('dimmed rows keep their row key and shared tile', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    final em = EmoteManager();
    addTearDown(em.dispose);
    final builder = MessageBuilder(
      emoteSource: em,
      badgeService: TwitchBadgeService(),
      thirdPartyBadgeService: ThirdPartyBadgeService(),
      onShowEmoteSheet: (_) {},
    );
    final messages = <TwitchMessage>[for (var i = 20; i > 0; i--) _msg(i)];
    final messageNotifier = ValueNotifier(0);
    final atBottom = ValueNotifier(true);
    final controller = ScrollController();
    final tileCache = <String, Map<String?, Widget>>{};
    final dimmed = <String>{'msg-5'};
    addTearDown(controller.dispose);
    addTearDown(messageNotifier.dispose);
    addTearDown(atBottom.dispose);

    Future<void> pumpView() => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatView(
            channel: 'test',
            messages: messages,
            tileCache: tileCache,
            atBottomNotifier: atBottom,
            messageNotifier: messageNotifier,
            scrollController: controller,
            messageBuilder: builder,
            onShowUserProfile: (_, _, _, {displayName}) {},
            isDimmed: (m) => dimmed.contains(m.messageId),
          ),
        ),
      ),
    );
    await pumpView();
    await tester.pump();

    expect(
      find.byKey(const ValueKey('msg-5')),
      findsOneWidget,
      reason: 'the row key must stay on the sliver child so moved rows find their slot',
    );
    expect(
      tester.widget(find.byKey(const ValueKey('msg-5'))),
      isA<RowGate>(),
      reason: 'the row key must stay on the sliver child so moved rows find their slot',
    );
    final cached5 = tileCache['test']!['msg-5']!;

    messages.insert(0, _msg(21));
    messageNotifier.value++;
    await tester.pump();

    expect(
      find.byKey(const ValueKey('msg-5')),
      findsOneWidget,
      reason: 'the row key must stay on the sliver child so moved rows find their slot',
    );
    expect(
      tester.widget(find.byKey(const ValueKey('msg-5'))),
      isA<RowGate>(),
      reason: 'the row key must stay on the sliver child so moved rows find their slot',
    );
    expect(
      identical(tileCache['test']!['msg-5'], cached5),
      isTrue,
      reason: 'dim must not poison or drop the shared tile cache',
    );

    dimmed
      ..clear()
      ..add('msg-6');
    messageNotifier.value++;
    await tester.pump();

    expect(
      tester.widget(find.byKey(const ValueKey('msg-6'))),
      isA<RowGate>(),
      reason: 'the row key must stay on the sliver child so moved rows find their slot',
    );
    expect(
      identical(tileCache['test']!['msg-5'], cached5),
      isTrue,
      reason: 'dim must not poison or drop the shared tile cache',
    );
  });
}
