import 'package:cached_network_image/cached_network_image.dart';
import 'package:ermchat/models/twitch_badge.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/third_party_badge_service.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/widgets/message_builder.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a backed-off badge url builds no image', (tester) async {
    const url = 'https://cdn.test/dead.webp';
    final builder = MessageBuilder(
      emoteSource: EmoteManager(),
      badgeService: TwitchBadgeService(),
      thirdPartyBadgeService: ThirdPartyBadgeService(),
      onShowEmoteSheet: (_) {},
    );
    BadgeLoadBackoff.instance.record(url, permanent: true);
    addTearDown(BadgeLoadBackoff.instance.clear);

    Widget row(String id) => Text.rich(
      TextSpan(
        children: builder.buildBadgeSpans(
          'test',
          TwitchMessage(
            login: 'user',
            text: id,
            messageId: id,
            badges: const [
              MessageBadge(
                setId: 'subscriber',
                versionId: '1',
                drawn: BadgeVersion(imageUrl: url),
              ),
            ],
          ),
        ),
      ),
    );

    await tester.pumpWidget(
      MaterialApp(home: Column(children: [row('a'), row('b')])),
    );

    expect(
      find.byType(CachedNetworkImage),
      findsNothing,
      reason: 'a URL the backoff holds off must not be requested again',
    );
  });
}
