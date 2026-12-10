import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:ermchat/models/twitch_badge.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/third_party_badge_service.dart';
import 'package:ermchat/services/twitch_api.dart';
import 'package:ermchat/services/twitch_auth.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/widgets/badge_image.dart';
import 'package:ermchat/widgets/emote_url_provider.dart';
import 'package:ermchat/widgets/inline_emote_view.dart';
import 'package:ermchat/widgets/message_builder.dart';
import 'package:ermchat/widgets/user_profile_sheet.dart';
import 'package:material_ui/material_ui.dart';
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
        await tester.pumpWidget(MaterialApp(home: Column(children: [row('a'), row('b')])));
        expect(find.byType(CachedNetworkImage), findsNothing, reason: 'a $surface backoff must not be requested again');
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
                cardBadges: const [CardBadge(url: cardUrl, label: 'Subscriber')],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byWidgetPredicate((widget) => widget is CachedNetworkImage && widget.imageUrl == cardUrl),
          findsNothing,
          reason: 'a $surface backoff must not be requested again',
        );
      }
    }
  });

  testWidgets('an animated webp badge rides the emote loop', (tester) async {
    // The stock player decodes every animated badge frame forever and each
    // emission lands off the shared grid, a cost no counter names.
    BadgeAnimationMemo.reset();
    addTearDown(BadgeAnimationMemo.reset);
    BadgeAnimationMemo.debugBytesLookup = (_) async => File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    // Bytes never arrive, so the routed view builds without playback timers.
    EmoteUrlProvider.debugFetchOverride = (_) => Completer<Uint8List>().future;
    addTearDown(() => EmoteUrlProvider.debugFetchOverride = null);
    addTearDown(EmoteUrlProvider.loadBackoff.clear);

    await tester.pumpWidget(
      const MaterialApp(home: BadgeImage(url: 'https://cdn.test/anim.webp', size: 18, circular: false)),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byType(InlineEmoteView), findsOneWidget, reason: 'an animated badge stayed on the stock player');
    await tester.pumpWidget(Container());
    await tester.pump();
  });

  testWidgets('a static or circular badge stays on the stock path', (tester) async {
    BadgeAnimationMemo.reset();
    addTearDown(BadgeAnimationMemo.reset);
    BadgeAnimationMemo.debugBytesLookup = (url) async => url.endsWith('anim.webp')
        ? File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync()
        : File('assets/erm_emote.png').readAsBytesSync();

    await tester.pumpWidget(
      const MaterialApp(
        home: Column(
          children: [
            BadgeImage(url: 'https://cdn.test/static.png', size: 18, circular: false),
            BadgeImage(url: 'https://cdn.test/anim.webp', size: 18, circular: true),
          ],
        ),
      ),
    );
    await tester.pump();
    expect(
      find.byType(InlineEmoteView),
      findsNothing,
      reason: 'static bytes and the circular cover fit must keep the stock path',
    );
    await tester.pumpWidget(Container());
    await tester.pump();
  });
}
