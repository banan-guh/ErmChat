import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/twitch_message.dart';
import '../push_config.dart';
import '../report_config.dart';
import '../services/bug_report_outbox.dart';
import '../services/analytics_service.dart';
import '../services/apns_push.dart';
import '../services/archive.dart';
import '../services/app_updates.dart';
import '../services/chat_history_controller.dart';
import '../services/command_handler.dart';
import '../services/ignore_manager.dart';
import '../services/mod_actions.dart';
import '../services/notification_service.dart';
import '../services/tts_controller.dart';
import '../services/twitch_auth.dart';
import '../util/prefs.dart';
import '../util/prefs_store.dart';
import '../widgets/broadcast_widgets.dart';
import '../widgets/chat_notice_bar.dart';
import 'app_providers.dart';
import 'channel_providers.dart';
import 'chat_signals.dart';
import 'emote_providers.dart';
import 'ui_state_providers.dart';
import '../util/settings.dart';

/// App-scope feature owners that screens consume instead of constructing.
/// Providers own construction and teardown; each resource owner registers
/// [Ref.onDispose]. Reads are imperative, so consumers use `ref.read`.
final analyticsServiceProvider = Provider<AnalyticsService>((ref) {
  final emoteManager = ref.read(emoteManagerProvider);
  // Opt-in: off until the saved preference says otherwise.
  final service = AnalyticsService(
    emoteLookup: (channel, senderTwitchId) =>
        emoteManager.byCodeForSender(channel, senderTwitchId),
    store: FileAnalyticsStore(),
    enabled: false,
  );
  void syncEnabled() {
    unawaited(service.setEnabled(Settings.analyticsEnabled.value));
  }

  PrefsStore.instance.addListener(syncEnabled);
  unawaited(Prefs.load().then((_) => syncEnabled()));
  ref.onDispose(() {
    PrefsStore.instance.removeListener(syncEnabled);
    unawaited(service.flush());
    service.dispose();
  });
  return service;
});

/// What's new after updating and the daily store version check.
final appUpdatesProvider = Provider<AppUpdates>((ref) {
  final updates = AppUpdates();
  ref.onDispose(updates.dispose);
  return updates;
});

final apnsPushProvider = Provider<ApnsPush>((ref) {
  final pings = ref.read(pingManagerProvider);
  final ignores = ref.read(ignoreManagerProvider);
  final session = ref.read(channelSessionProvider);
  final auth = ref.read(twitchAuthProvider);
  final readyWaiters = <Completer<void>>[];
  bool isReady() => ref.read(chatReadyProvider) && !session.channelsPending;
  void checkReady() {
    if (!isReady()) return;
    for (final waiter in readyWaiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
    readyWaiters.clear();
  }

  Future<void> waitForReady() {
    if (isReady()) return Future<void>.value();
    final waiter = Completer<void>();
    readyWaiters.add(waiter);
    return waiter.future;
  }

  final push = ApnsPush(
    active:
        defaultTargetPlatform == TargetPlatform.iOS &&
        !kIsWeb &&
        PushConfig.endpoint.isNotEmpty,
    endpoint: PushConfig.endpoint,
    ready: waitForReady,
    registration: () async {
      final token = auth.accessToken;
      if (token == null) return null;
      return (
        token: token,
        rules: ApnsPush.rules(
          pingRules: pings.rules,
          channels: session.channelNames,
          displayName: pings.displayName,
          blocked: {
            ...ref.read(blockedLoginsProvider),
            for (final u in ignores.users)
              if (!u.isRegex) u.pattern,
          },
          pausedUntil: ref.read(notificationPauseProvider),
        ),
      );
    },
  );
  if (push.active) {
    session.addListener(checkReady);
    ref.listen(chatReadyProvider, (_, next) {
      if (next) checkReady();
    });
    ref.onDispose(() => session.removeListener(checkReady));
    var waitingForReady = false;
    void syncPush({bool unregisterFirst = false}) {
      final enabled = ref.read(mentionPushProvider);
      if (unregisterFirst) unawaited(push.sync(push: false));
      if (!enabled) return;
      if (ref.read(chatReadyProvider)) {
        unawaited(push.sync(push: true));
        return;
      }
      if (waitingForReady) return;
      waitingForReady = true;
      late final ProviderSubscription<bool> sub;
      sub = ref.listen(chatReadyProvider, (_, next) {
        if (!next) return;
        waitingForReady = false;
        sub.close();
        unawaited(push.sync(push: true));
      });
    }

    // The server's copy follows the rules, channels and mute; an unchanged
    // registration is never resent.
    final refresh = push.refresh;
    pings.addListener(refresh);
    ignores.addListener(refresh);
    session.addListener(refresh);
    ref.listen(blockedLoginsProvider, (_, _) => refresh());
    ref.listen(notificationPauseProvider, (_, _) => refresh());
    ref.listen(mentionPushProvider, (_, _) => syncPush());
    Object? identity = auth.userId ?? auth.login ?? auth.accessToken;
    ref.listen(twitchAuthTickProvider, (_, _) {
      // Let every auth listener apply its account-scoped reset first.
      scheduleMicrotask(() {
        final next = auth.userId ?? auth.login ?? auth.accessToken;
        final switched = identity != null && identity != next;
        identity = next;
        if (switched) unawaited(push.clearNotifications());
        syncPush(unregisterFirst: switched);
      });
    });
    final connectivity = ref.read(connectivityServiceProvider);
    ref.listen(connectivityTickProvider, (_, _) {
      if (connectivity.isOnline) push.retry();
    });
    ref.onDispose(() {
      pings.removeListener(refresh);
      ignores.removeListener(refresh);
      session.removeListener(refresh);
    });
  }
  ref.onDispose(push.dispose);
  return push;
});

final notificationServiceProvider = Provider<NotificationService>((ref) {
  final service = NotificationService(strings: ref.read(stringsProvider));
  ref.onDispose(service.dispose);
  return service;
});

final ttsControllerProvider = Provider<TtsController>((ref) {
  final controller = TtsController(strings: ref.read(stringsProvider));
  void sync() => unawaited(controller.loadFromPrefs());
  PrefsStore.instance.addListener(sync);
  ref.onDispose(() {
    PrefsStore.instance.removeListener(sync);
    unawaited(controller.shutdown());
  });
  return controller;
});

final modActionsProvider = Provider<ModActions>((ref) {
  final session = ref.read(sessionProvider);
  return ModActions(
    twitchApi: ref.read(twitchApiProvider),
    getChannelUserIds: ref.read(channelUserIdsProvider),
    getCurrentUserId: () => session.userId,
    strings: ref.read(stringsProvider),
  );
});

final chatNoticeProvider = Provider<ChatNoticeController>((ref) {
  final controller = ChatNoticeController();
  ref.onDispose(controller.dispose);
  return controller;
});

/// Overridden in `main.dart` with the loaded `TwitchAuth` instance so the
/// secure-storage registry is not rebuilt per read.
final twitchAuthProvider = Provider<TwitchAuth>((ref) {
  final auth = TwitchAuth();
  ref.onDispose(auth.dispose);
  return auth;
});

/// Broadcast chat widgets (hype train, poll, prediction) plus test fakes.
final broadcastWidgetsProvider = Provider<BroadcastWidgets>((ref) {
  final widgets = BroadcastWidgets(
    selectedChannel: () => ref.read(selectedChannelProvider),
    emotes: ref.read(emoteManagerProvider),
    paints: ref.read(sevenTvPaintServiceProvider),
    messageColor: (channel, id) =>
        ref.read(chatProvider).channelFor(channel)?.messages.byId(id)?.color,
  );
  ref.listen(selectedChannelProvider, (_, next) {
    widgets.onSelectionChanged(next);
  });
  ref.onDispose(widgets.dispose);
  return widgets;
});

/// History backfill owner. Wired from providers and consumed by the pipeline
/// (reconnect refetch) and the shell (boot/join merge); reheals history rows
/// baked before their catalog landed via the emote store listener.
final chatHistoryControllerProvider = Provider<ChatHistoryController>((ref) {
  final controller = ChatHistoryController(
    chat: ref.read(chatProvider),
    session: ref.read(sessionProvider),
    recentMessages: ref.read(recentMessagesServiceProvider),
    ignoreManager: ref.read(ignoreManagerProvider),
    pingManager: ref.read(pingManagerProvider),
    userStore: ref.read(userStoreProvider),
    emoteManager: ref.read(emoteManagerProvider),
    badgeService: ref.read(badgeServiceProvider),
    maxMessages: () => ref.read(maxMessagesPerChannelProvider),
    recentMessagesLimit: () => Settings.historyFetchLimit,
    emoteReloading: ref.read(emoteSignalsProvider).busy,
    archive: ref.read(archiveProvider),
    liveSince: (channel) async {
      final auth = ref.read(twitchAuthProvider);
      final id = ref.read(chatProvider).channelFor(channel)?.info.broadcasterId;
      if (!auth.isConfigured || id == null) return null;
      final stream = await ref.read(twitchApiProvider).getStreamInfo(auth, id);
      return DateTime.tryParse(stream?['started_at'] as String? ?? '');
    },
  );
  ref.onDispose(controller.dispose);
  return controller;
});

/// The history archive, or null when it is turned off. Nullable so tests
/// can inject none.
final archiveProvider = Provider<Archive?>((ref) {
  if (!Settings.archiveEnabled.value) return null;
  final archive = Archive.inAppSupport();
  // Fetch results land in the set history, so reads can rebuild a set as it
  // was. Only real results count: a cleared cache or a provider turned off
  // records nothing.
  final emotes = ref.read(emoteManagerProvider).store;
  final badges = ref.read(badgeServiceProvider);
  final ignores = ref.read(ignoreManagerProvider);
  archive.reader.rewrite = (m) => rewriteMessageKeywords(m, ignores);
  archive.reader.deadIds = () => emotes.deadIds;
  final sets = archive.sets
    ..visibility = () => (
      disabled: emotes.disabledProviders,
      allowUnlisted: emotes.allowUnlisted7tv,
    );
  final stops = [
    emotes.fetched.add(
      (f) =>
          unawaited(sets.observeEmotes(f.channel ?? '', f.provider, f.emotes)),
    ),
    emotes.sevenTvChanged.add(
      (d) => unawaited(
        sets.observeSevenTvDelta(
          d.channel,
          added: d.added,
          removedIds: d.removedIds,
          renamed: d.renamed,
        ),
      ),
    ),
    badges.fetched.add(
      (f) => unawaited(sets.observeBadges(f.channel ?? '', f.sets)),
    ),
  ];
  ref.onDispose(() {
    for (final stop in stops) {
      stop();
    }
    archive.dispose();
  });
  return archive;
});

/// Slash-command handler. It owns no resources; whisper routing emits
/// [ChatUiSignals] so it never holds a screen reference.
final commandHandlerProvider = Provider<CommandHandler>((ref) {
  final chat = ref.read(chatProvider);
  final session = ref.read(sessionProvider);
  final signals = ref.read(chatUiSignalsProvider);

  return CommandHandler(
    twitchApi: ref.read(twitchApiProvider),
    irc: ref.read(ircServiceProvider),
    modActions: ref.read(modActionsProvider),
    getChannelUserIds: ref.read(channelUserIdsProvider),
    getCurrentUserId: () => session.userId,
    strings: ref.read(stringsProvider),
    getCurrentUserLogin: () => session.login,
    addSystemMessage: (channel, text) => chat
        .channelFor(channel)
        ?.addSystemMessage(
          text,
          maxMessages: ref.read(maxMessagesPerChannelProvider),
        ),
    whisperAddSystemMessage: (channel, text) =>
        signals.whisperSystem.emit((channel: channel, text: text)),
    onWhisperSent: (target, message) =>
        signals.whisperSent.emit((target: target, message: message)),
    onUserBlocked: (login) =>
        ref.read(blockedLoginsProvider.notifier).add(login.toLowerCase()),
    onUserUnblocked: (login) =>
        ref.read(blockedLoginsProvider.notifier).remove(login.toLowerCase()),
  );
});

/// Routes a mention ping to the notification service when mention push is on
/// and the app is backgrounded, or foreground when opted in. Owns the ping
/// dedup set (shared-chat mirrors a message under a different room-local id
/// but the same source id).
class MentionNotifier {
  MentionNotifier(this._ref);

  final Ref _ref;
  final _recentMentionPings = <String>{};

  void handle(String channel, TwitchMessage msg) {
    if (!_ref.read(mentionPushProvider)) return;
    if (_ref.read(notificationPauseProvider.notifier).paused) return;
    if (!_ref.read(backgroundedProvider)) {
      if (!Settings.mentionNotifyForeground.value) return;
      // The user is already reading the channel on screen.
      final shown = _ref.read(selectedChannelProvider);
      if (shown != null && shown.toLowerCase() == channel.toLowerCase()) return;
    }
    if (msg.isHistory) return;
    // Per-rule opt-in: only rules with "notify" enabled may buzz.
    if (!(msg.highlight?.notify ?? false)) return;
    final pingKey = msg.sourceMessageId ?? msg.messageId;
    if (pingKey != null) {
      if (!_recentMentionPings.add(pingKey)) return;
      while (_recentMentionPings.length > 64) {
        _recentMentionPings.remove(_recentMentionPings.first);
      }
    }
    _ref
        .read(notificationServiceProvider)
        .showMentionNotification(
          channel: channel,
          userName: msg.displayName,
          message: msg.text,
        );
  }

  void dispose() => _recentMentionPings.clear();
}

final mentionNotifierProvider = Provider<MentionNotifier>((ref) {
  final notifier = MentionNotifier(ref);
  ref.onDispose(notifier.dispose);
  return notifier;
});

/// Bridges any provider-owned [ChangeNotifier] to Riverpod so widgets observe
/// it with `ref.listen` instead of a manual listener. A [ValueNotifier] is a
/// [ChangeNotifier], so this also serves the pipeline connection-state port.
class ChangeNotifierTick extends Notifier<int> {
  ChangeNotifierTick(this._select);

  final ChangeNotifier Function(Ref ref) _select;

  @override
  int build() {
    final notifier = _select(ref);
    void onChange() => state = state + 1;
    notifier.addListener(onChange);
    ref.onDispose(() => notifier.removeListener(onChange));
    return 0;
  }
}

final twitchAuthTickProvider = NotifierProvider<ChangeNotifierTick, int>(
  () => ChangeNotifierTick((ref) => ref.watch(twitchAuthProvider)),
);

final connectivityTickProvider = NotifierProvider<ChangeNotifierTick, int>(
  () => ChangeNotifierTick((ref) => ref.watch(connectivityServiceProvider)),
);

/// Bumped when the pipeline reconnects, so the shell can refresh emote data
/// without owning the history refetch.
class ReconnectedTick extends Notifier<int> {
  @override
  int build() => 0;

  void bump() => state++;
}

final reconnectedTickProvider = NotifierProvider<ReconnectedTick, int>(
  ReconnectedTick.new,
);

/// In-app bug report outbox. Loads on first read and resends queued reports
/// whenever the network returns or the signed-in account changes.
final bugReportOutboxProvider = Provider<BugReportOutbox>((ref) {
  final auth = ref.read(twitchAuthProvider);
  final outbox = BugReportOutbox(
    endpoint: ReportConfig.endpoint,
    fallbackEndpoint: ReportConfig.fallbackEndpoint,
    secret: ReportConfig.secret,
    accessToken: () => auth.accessToken,
    strings: ref.read(stringsProvider),
  );
  unawaited(
    outbox.load().then((_) async {
      await outbox.flush();
      await outbox.refreshStatus();
    }),
  );
  final connectivity = ref.read(connectivityServiceProvider);
  ref.listen(connectivityTickProvider, (_, _) {
    if (connectivity.isOnline) unawaited(outbox.flush());
  });
  ref.listen(twitchAuthTickProvider, (_, _) => unawaited(outbox.flush()));
  ref.onDispose(outbox.dispose);
  return outbox;
});

/// Rebuild tick for screens rendering the outbox.
final bugReportOutboxTickProvider = NotifierProvider<ChangeNotifierTick, int>(
  () => ChangeNotifierTick((ref) => ref.watch(bugReportOutboxProvider)),
);
