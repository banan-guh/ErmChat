import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/models/highlight_state.dart';
import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/chat/chat.dart';
import 'package:ermchat/client/session.dart';
import 'package:ermchat/irc/message.dart';
import 'package:ermchat/services/chat_ingestion.dart';
import 'package:ermchat/services/chat_sender.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/moderation_hub.dart';
import 'package:ermchat/services/twitch_auth.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/irc/decode/decoder.dart';
import 'package:ermchat/irc/transport/read.dart';
import 'package:ermchat/irc/transport/write.dart';
import 'package:ermchat/services/user_store.dart';

import '../helpers.dart';

void main() {
  ChatIngestion makeIngestion(EmoteManager emoteManager) {
    final irc = IrcService();
    final ircRead = IrcReadService();
    final session = Session();
    final auth = TwitchAuth();
    final chat = Chat();
    final sender = ChatSender(
      irc: irc,
      session: session,
      twitchAuth: auth,
      onCommand: (_, _, _) {},
      getReplyToMsg: () => null,
      setReplyToMsg: (_) {},
      onSystemMessage: (_, _) {},
      slowModeSeconds: (_) => 0,
      selfBadges: (_) => const {},
    );
    final moderation = ModerationHub(
      chat: chat,
      session: session,
      isModerationActive: (_) => false,
      onSystemMessage: (_, _) {},
      onSelfTimeoutArmed: (_, _) {},
      onSelfTimeoutCleared: (_) {},
    );
    return ChatIngestion(
      irc: irc,
      ircRead: ircRead,
      readDecoder: IrcChatDecoder(ircRead.onIrcMessage),
      writeDecoder: IrcChatDecoder(irc.onIrcMessage),
      chat: chat,
      session: session,
      userStore: UserStore(),
      emoteManager: emoteManager,
      badgeService: TwitchBadgeService(),
      twitchAuth: auth,
      sender: sender,
      moderation: moderation,
      mentionsChannel: '@mentions',
      getMaxMessagesPerChannel: () => 500,
      getSelectedChannel: () => null,
      isModerationActive: (_) => false,
      isJoinFailureNotified: (_) => false,
      onSystemMessage: (_, _, {accent, messageId}) {},
    );
  }

  test('ingesting messages fires no per-sender 7TV lookups', () async {
    SharedPreferences.setMockInitialValues({});
    var sevenTvHttp = 0;
    final manager = EmoteManager(
      fetchStagger: Duration.zero,
      sevenTvOwnedSetIdsFetcher: (_) async {
        sevenTvHttp++;
        return [];
      },
      sevenTvEmoteSetFetcher: (_) async {
        sevenTvHttp++;
        return [];
      },
    );
    final ingestion = makeIngestion(manager);

    // Live message with unknown words: no listing fetch.
    ingestion.onMessage(
      TwitchMessage(login: 'someone', text: 'SomeUnknownWord hello', userId: 'sender-1', channel: 'ch'),
    );
    // History message: same.
    ingestion.onMessage(
      TwitchMessage(
        login: 'someone',
        text: 'SomeUnknownWord hello',
        userId: 'sender-1',
        channel: 'ch',
        isHistory: true,
      ),
    );
    await pumpEventQueue();

    expect(sevenTvHttp, 0);
  });

  test('own echo records sent emotes as recents, others do not', () async {
    SharedPreferences.setMockInitialValues({});
    final manager = EmoteManager(fetchStagger: Duration.zero);
    manager.updateSevenTvEmotes(
      'ch',
      added: [
        makeTestEmote(id: 'e1', code: 'Alpha', type: EmoteType.sevenTv, scope: EmoteScope.channel),
        makeTestEmote(id: 'e2', code: 'Bravo', type: EmoteType.sevenTv, scope: EmoteScope.channel),
      ],
    );
    final ingestion = makeIngestion(manager);

    ingestion.onOwnIrcMessage(
      IrcMessage(
        tags: const {},
        prefix: ':viewer!viewer@viewer.tmi.twitch.tv',
        command: 'PRIVMSG',
        params: const ['#ch'],
        trailing: 'Alpha',
      ),
    );
    await pumpEventQueue();
    expect(manager.recentEmoteIds, contains('e1'));

    // Another viewer's message never feeds recents, even when it carries an
    // emote the viewer can send.
    ingestion.onMessage(TwitchMessage(login: 'someone', text: 'Bravo', channel: 'ch', userId: 'other-1'));
    await pumpEventQueue();
    expect(manager.recentEmoteIds, contains('e1'));
    expect(manager.recentEmoteIds, isNot(contains('e2')));
  });

  test('a synchronous burst inserts once and notifies once', () async {
    SharedPreferences.setMockInitialValues({});
    final chat = Chat();
    addTearDown(chat.dispose);
    chat.ensure('ch');
    chat.filter.rule = (m) => m.login == 'spammer';
    final archived = <String?>[];
    final shown = <String?>[];
    final pinged = <String?>[];
    final irc = IrcService();
    final ircRead = IrcReadService();
    final session = Session();
    final auth = TwitchAuth();
    final ingestion = ChatIngestion(
      irc: irc,
      ircRead: ircRead,
      readDecoder: IrcChatDecoder(ircRead.onIrcMessage),
      writeDecoder: IrcChatDecoder(irc.onIrcMessage),
      chat: chat,
      session: session,
      userStore: UserStore(),
      emoteManager: EmoteManager(fetchStagger: Duration.zero),
      badgeService: TwitchBadgeService(),
      twitchAuth: auth,
      sender: ChatSender(
        irc: irc,
        session: session,
        twitchAuth: auth,
        onCommand: (_, _, _) {},
        getReplyToMsg: () => null,
        setReplyToMsg: (_) {},
        onSystemMessage: (_, _) {},
        slowModeSeconds: (_) => 0,
        selfBadges: (_) => const {},
      ),
      moderation: ModerationHub(
        chat: chat,
        session: session,
        isModerationActive: (_) => false,
        onSystemMessage: (_, _) {},
        onSelfTimeoutArmed: (_, _) {},
        onSelfTimeoutCleared: (_) {},
      ),
      mentionsChannel: '@mentions',
      getMaxMessagesPerChannel: () => 500,
      getSelectedChannel: () => null,
      isModerationActive: (_) => false,
      isJoinFailureNotified: (_) => false,
      onSystemMessage: (_, _, {accent, messageId}) {},
      onArchiveMessage: (_, msg) => archived.add(msg.messageId),
      onChatMessage: (_, msg) => shown.add(msg.messageId),
      onMention: (_, msg) => pinged.add(msg.messageId),
    );
    addTearDown(ingestion.dispose);

    final channel = chat.channelFor('ch')!;
    var msgVer = 0;
    var thrVer = 0;
    var unreadVer = 0;
    var bump = 0;
    var mirror = 0;
    channel.messages.version.addListener(() => msgVer++);
    channel.threads.version.addListener(() => thrVer++);
    chat.unreadVersion.addListener(() => unreadVer++);
    chat.mentionsBump.addListener(() => bump++);
    chat.mentions.version.addListener(() => mirror++);

    const mention = HighlightState(types: {HighlightType.username});
    TwitchMessage row(String id, {String login = 'user', HighlightState? highlight}) =>
        TwitchMessage(login: login, text: 'hello $id', messageId: id, channel: 'ch', highlight: highlight);

    ingestion.onMessage(row('m1'));
    ingestion.onMessage(row('m2', highlight: mention));
    ingestion.onMessage(row('m1'));
    ingestion.onMessage(row('m3', login: 'spammer', highlight: mention));
    ingestion.onMessage(row('m4', highlight: mention));

    expect(channel.messages.length, 0, reason: 'the burst waits for the window');
    expect(msgVer, 0, reason: 'no notify before the window flushes');

    await pumpEventQueue();

    expect([for (final m in channel.messages.items) m.messageId], ['m4', 'm3', 'm2', 'm1']);
    expect(msgVer, 1, reason: 'one row-list bump per burst, not one per row');
    expect(thrVer, 0, reason: 'no thread rows in the burst, no index bump');
    expect(unreadVer, 1, reason: 'one tab rebuild per burst, not one per row');
    expect(bump, 1, reason: 'one bell bump per burst, not one per row');
    expect(mirror, 1, reason: 'one inbox mirror per burst, not one per row');
    expect(archived, ['m1', 'm2', 'm3', 'm4'], reason: 'archive sees every insert in arrival order');
    expect(shown, ['m1', 'm2', 'm4'], reason: 'hidden rows never render');
    expect(pinged, ['m2', 'm4'], reason: 'hidden mentions never ping');
    expect(chat.unreadMentions, 2);
  });
}
