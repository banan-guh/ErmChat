import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/third_party_badge_service.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/widgets/message_builder.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  MessageBuilder makeBuilder(EmoteManager em) => MessageBuilder(
    emoteSource: em,
    badgeService: TwitchBadgeService(),
    thirdPartyBadgeService: ThirdPartyBadgeService(),
    onShowEmoteSheet: (_) {},
  );

  TwitchMessage makeMsg() => TwitchMessage(
    login: 'user',
    text: 'Pog',
    channel: 'test',
    messageId: 'm1',
  );

  test('spans are cached and stay frozen across catalog changes', () async {
    final em = EmoteManager();
    final msg = makeMsg();
    final builder = makeBuilder(em);
    final spans = builder.buildMessageSpans(msg, 'test', Colors.black);
    expect(builder.bodyIsCached(msg, spans), isTrue);
    expect(spans.any((s) => s is WidgetSpan), isFalse);
    expect(
      identical(builder.buildMessageSpans(msg, 'test', Colors.black), spans),
      isTrue,
    );

    // A live 7TV delta and a full refetch never retroactively re-render.
    em.updateSevenTvEmotes(
      'test',
      added: [
        const Emote(
          id: 'e1',
          code: 'Pog',
          meta: SevenTvMeta(),
          scales: {EmoteScale.medium: 'https://example.com/pog.png'},
        ),
      ],
    );
    expect(
      identical(builder.buildMessageSpans(msg, 'test', Colors.black), spans),
      isTrue,
    );

    await em.storeUserTwitchEmotes({
      'test': [
        const Emote(
          id: 's1',
          code: 'Sub',
          meta: TwitchMeta(kind: TwitchEmoteKind.sub),
          scales: {EmoteScale.medium: 'https://example.com/s1.png'},
          scope: EmoteScope.channel,
        ),
      ],
    });
    expect(em.version, greaterThan(0));
    expect(
      identical(builder.buildMessageSpans(msg, 'test', Colors.black), spans),
      isTrue,
    );
  });

  test('spans rebuild when a restamp reassigns the tokens', () {
    final em = EmoteManager();
    final msg = makeMsg()..emoteTokens = const [];
    final builder = makeBuilder(em);
    final spans = builder.buildMessageSpans(msg, 'test', Colors.black);
    expect(spans.any((s) => s is WidgetSpan), isFalse);

    // A history restamp assigns a new token list: same catalog version,
    // new identity, so the memo drops and the emote renders.
    em.updateSevenTvEmotes(
      'test',
      added: [
        const Emote(
          id: 'e1',
          code: 'Pog',
          meta: SevenTvMeta(),
          scales: {EmoteScale.medium: 'https://example.com/pog.png'},
        ),
      ],
    );
    msg.emoteTokens = em.parseMessageEmotes(msg, lookupChannel: 'test');

    final re = builder.buildMessageSpans(msg, 'test', Colors.black);
    expect(identical(re, spans), isFalse);
    expect(re.any((s) => s is WidgetSpan), isTrue);
  });
}
