import 'package:cached_network_image/cached_network_image.dart';
import 'package:ermchat/models/twitch_badge.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/third_party_badge_service.dart';
import 'package:ermchat/services/twitch_api.dart';
import 'package:ermchat/services/twitch_auth.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/widgets/badge_image.dart';
import 'package:ermchat/widgets/message_builder.dart';
import 'package:ermchat/widgets/user_profile_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  testWidgets('a backed-off badge url builds no image', (tester) async {
    const messageUrl = 'https://cdn.test/dead.webp';
    const cardUrl = 'https://cdn.test/dead-card.webp';
    BadgeLoadBackoff.instance.record(messageUrl, permanent: true);
    BadgeLoadBackoff.instance.record(cardUrl, permanent: true);
    addTearDown(BadgeLoadBackoff.instance.clear);

    for (final surface in ['message', 'card']) {
      if (surface == 'message') {
        final builder = MessageBuilder(
          emoteSource: EmoteManager(),
          badgeService: TwitchBadgeService(),
          thirdPartyBadgeService: ThirdPartyBadgeService(),
          onShowEmoteSheet: (_) {},
        );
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
                    drawn: BadgeVersion(imageUrl: messageUrl),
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
          reason: 'a $surface backoff must not be requested again',
        );
      } else {
        final api = TwitchApi(
          client: MockClient(
            (_) async => http.Response(
              '{"data": [{"id": "123", "login": "testuser", '
              '"display_name": "TestUser", '
              '"created_at": "2020-01-01T00:00:00Z", '
              '"profile_image_url": "https://example.com/img.png"}]}',
              200,
            ),
          ),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: UserProfileSheet(
                username: 'testuser',
                userId: '123',
                displayName: 'TestUser',
                twitchApi: api,
                twitchAuth: TwitchAuth()..accessToken = 'test-token',
                messageController: TextEditingController(),
                focusNode: FocusNode(),
                onClose: () {},
                cardBadges: const [
                  CardBadge(url: cardUrl, label: 'Subscriber'),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byWidgetPredicate(
            (widget) =>
                widget is CachedNetworkImage && widget.imageUrl == cardUrl,
          ),
          findsNothing,
          reason: 'a $surface backoff must not be requested again',
        );
      }
    }
  });
}
