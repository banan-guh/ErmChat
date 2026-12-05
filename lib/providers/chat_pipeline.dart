import 'dart:async';
import 'dart:ui' show Color;

import 'package:clock/clock.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/chat_connection_manager.dart';
import '../services/ignore_manager.dart';
import '../services/message_policy.dart';
import '../services/seven_tv_presence.dart';
import '../util/friendly_error.dart';
import '../util/log.dart';
import 'app_providers.dart';
import 'chat_signals.dart';
import 'feature_providers.dart';
import 'ui_state_providers.dart';
import '../util/settings.dart';

export 'chat_signals.dart';

/// The chat pipeline, wired entirely from providers. The adapter below maps
/// read-state providers and the signal sink onto the manager's
/// [ChatViewBridge] / [ChatSinks] ports; the shell drives connect/reconnect
/// and observes the result.
final chatPipelineProvider = Provider<ChatConnectionManager>((ref) {
  final chat = ref.read(chatProvider);
  final session = ref.read(sessionProvider);
  final signals = ref.read(chatUiSignalsProvider);
  final archive = ref.read(archiveProvider);

  // Kernel system-line write plus truncate, shared by every system sink.
  // [keep] archives the row it inserted, the newest one.
  void writeSystem(
    String channel,
    String text, {
    Color? accent,
    String? messageId,
    bool keep = false,
  }) {
    final target = chat.channelFor(channel);
    final added =
        target?.addSystemMessage(
          text,
          accent: accent,
          messageId: messageId,
          maxMessages: ref.read(maxMessagesPerChannelProvider),
        ) ??
        false;
    if (added && keep) {
      archive?.writer.add(channel, target!.messages.items.first);
    }
  }

  final ignores = ref.read(ignoreManagerProvider);
  chat.filter.rule = ChatHideRule(
    isReady: () => ref.read(chatReadyProvider),
    isBlocked: (login) =>
        ref.read(blockedLoginsProvider).contains(login.toLowerCase()),
    ignoreManager: ignores,
    sharedChatMode: () => Settings.sharedChatMode.value,
  ).call;
  final refilter = chat.filter.invalidate;
  // Keyword rules start from the text as sent, so an edit reaches rows
  // already in the buffer. A rewritten row parses its emotes again on render.
  void rewrite() {
    for (final name in chat.names) {
      chat.channelFor(name)?.rewriteRows((msg) {
        if (!rewriteMessageKeywords(msg, ignores)) return false;
        msg.emoteTokens = null;
        return true;
      });
    }
  }

  void onIgnores() {
    rewrite();
    refilter();
  }

  ref.listen(chatReadyProvider, (_, _) => refilter());
  ref.listen(blockedLoginsProvider, (_, _) => refilter());
  ignores.addListener(onIgnores);
  Settings.sharedChatMode.addListener(refilter);
  ref.onDispose(() {
    ignores.removeListener(onIgnores);
    Settings.sharedChatMode.removeListener(refilter);
  });

  final manager = ChatConnectionManager(
    ChatConnectionConfig(
      services: ChatServices(
        twitchApi: ref.read(twitchApiProvider),
        eventSub: ref.read(eventSubServiceProvider),
        pubSub: ref.read(pubSubServiceProvider),
        irc: ref.read(ircServiceProvider),
        ircRead: ref.read(ircReadServiceProvider),
        sevenTvClient: ref.read(sevenTvClientProvider),
        emoteManager: ref.read(emoteManagerProvider),
        badgeService: ref.read(badgeServiceProvider),
        userStore: ref.read(userStoreProvider),
        twitchAuth: ref.read(twitchAuthProvider),
        pingManager: ref.read(pingManagerProvider),
        ignoreManager: ref.read(ignoreManagerProvider),
        joinBudget: ref.read(joinBudgetProvider),
        sevenTvPresence: SevenTvPresence(),
      ),
      chat: chat,
      session: session,
      bridge: ChatViewBridge(
        mentionsChannel: '@mentions',
        getSelectedChannel: () => ref.read(selectedChannelProvider),
        getMaxMessagesPerChannel: () => ref.read(maxMessagesPerChannelProvider),
        onSystemMessage: (channel, text, {accent, messageId, keep = false}) =>
            writeSystem(
              channel,
              text,
              accent: accent,
              messageId: messageId,
              keep: keep,
            ),
        onConnStatus: (channel, status) => chat
            .channelFor(channel)
            ?.addConnStatus(
              status,
              maxMessages: ref.read(maxMessagesPerChannelProvider),
            ),
        onBanner: signals.banner.emit,
        onLoginExpired: signals.loginExpired.emit,
        onSendNotDelivered: signals.sendNotDelivered.emit,
        onFocusComposer: signals.focusComposer.emit,
        strings: ref.read(stringsProvider),
      ),
      sinks: ChatSinks(
        onCommand: (text, channel, auth) async {
          try {
            await ref.read(commandHandlerProvider).handle(text, channel, auth);
          } catch (e) {
            logDebug('[Command] $text failed: $e');
            final l = ref.read(stringsProvider)();
            writeSystem(channel, l.commandFailed(friendlyError(e, l: l)));
          }
        },
        getReplyToMsg: () => ref.read(replyToProvider),
        setReplyToMsg: (value) => ref.read(replyToProvider.notifier).set(value),
        onReconnected: () {
          ref.read(chatHistoryControllerProvider).refetchAll(at: clock.now());
          ref.read(reconnectedTickProvider.notifier).bump();
        },
        onMention: (channel, msg) =>
            ref.read(mentionNotifierProvider).handle(channel, msg),
        onWhisper: signals.whisper.emit,
        getMacros: () => ref.read(macrosProvider),
        isBlocked: (login) =>
            ref.read(blockedLoginsProvider).contains(login.toLowerCase()),
        onAnalyticsMessage: (channel, msg) =>
            ref.read(analyticsServiceProvider).recordMessage(channel, msg),
        onArchiveMessage: archive == null
            ? null
            : (channel, msg) => archive.writer.add(channel, msg),
        onArchiveStreamSeen: archive == null
            ? null
            : (channel, id, startedAt, title, game) => archive.recordStream(
                channel: channel,
                id: id,
                startedAt: startedAt,
                title: title,
                game: game,
              ),
        onArchiveStreamEnded: archive?.endStream,
        onArchiveModeration: archive?.recordModeration,
        onAnalyticsModeration: (channel, isTimeout) => ref
            .read(analyticsServiceProvider)
            .recordModeration(channel, isTimeout),
        onHypeTrain: (event) =>
            ref.read(broadcastWidgetsProvider).onHypeTrain(event),
        onPoll: (event) => ref.read(broadcastWidgetsProvider).onPoll(event),
        onPrediction: (event) =>
            ref.read(broadcastWidgetsProvider).onPrediction(event),
        onPinned: (event) => ref.read(broadcastWidgetsProvider).onPinned(event),
        onChatMessage: (channel, msg) => ref
            .read(ttsControllerProvider)
            .handleMessage(channel, msg, ref.read(selectedChannelProvider)),
      ),
    ),
  );
  ref.read(broadcastWidgetsProvider).onPinRefresh = (channel) =>
      unawaited(manager.syncPin(channel));
  ref.onDispose(manager.dispose);
  return manager;
});

/// Mirrors the pipeline connection-state port as Riverpod state so the shell
/// observes it with [ref.listen] instead of a manual listener.
final connectionStateProvider = NotifierProvider<ChangeNotifierTick, int>(
  () => ChangeNotifierTick(
    (ref) => ref.watch(chatPipelineProvider).connectionStateNotifier,
  ),
);
