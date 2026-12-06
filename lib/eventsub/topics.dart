import 'dart:async';

import '../chat/chat.dart';
import '../client/session.dart';
import '../services/twitch_api.dart';
import '../services/twitch_auth.dart';
import '../util/log.dart';
import 'transport/connection.dart';

/// Owns EventSub subscription lifecycle: family sets, subscribe paths,
/// resubscribe, and gate predicates.
class EventSubTopics {
  EventSubTopics({
    required this.twitchApi,
    required this.twitchAuth,
    required this.session,
    required this.chat,
    required this.eventSub,
    DateTime Function()? now,
    Future<void> Function(Duration)? delay,
    this.resubscribeStagger = defaultResubscribeStagger,
  }) : _now = now ?? DateTime.now,
       _delay = delay ?? Future.delayed;

  final DateTime Function() _now;

  /// Delay between channels in a serialized resubscribe.
  final Duration resubscribeStagger;

  static const defaultResubscribeStagger = Duration(milliseconds: 75);

  /// Test seam for the pacing wait; production waits for real.
  final Future<void> Function(Duration) _delay;

  /// Retry interval for refused mod families.
  static const roleRetryInterval = Duration(minutes: 10);

  /// Minimum gap between creates; holds bursts under the 800/min quota.
  static const minSubscribeGap = Duration(milliseconds: 100);

  // Serializes concurrent creates onto one cadence.
  Future<void> _subscribeSlot = Future.value();
  DateTime? _lastSubscribeAt;

  // Last reported mod role per channel and last refused-family retry.
  final _selfModerator = <String, bool>{};
  final _roleRetriedAt = <String, DateTime>{};

  // Channels with requested families, so a late mod role still subscribes.
  final _joined = <String>{};

  final TwitchApi twitchApi;
  final TwitchAuth twitchAuth;
  final Session session;
  final Chat chat;
  final EventSubService eventSub;

  // Active channel.moderate v2; EventSub replaces IRC CLEARCHAT/CLEARMSG.
  final _moderationChannels = <String>{};
  // 403-refused moderation (not a mod); persists across session reconnects.
  final _moderationSkippedChannels = <String>{};
  // AutoMod queue pair: 403 skip per account, active per session.
  final _automodChannels = <String>{};
  final _automodSkippedChannels = <String>{};
  // Mod feed pair (shield, shoutout, warning complements to moderate).
  final _feedChannels = <String>{};
  final _feedSkippedChannels = <String>{};
  // Inbox pair (unban requests, public term updates); drives inbox/terms tabs.
  final _inboxChannels = <String>{};
  final _inboxSkippedChannels = <String>{};
  // Trust pair (settings updates, suspicious users); drives Setup tab.
  final _trustChannels = <String>{};
  final _trustSkippedChannels = <String>{};
  // Points pair (rewards, redemptions); broadcaster-only, isolated from widgets.
  final _pointsChannels = <String>{};
  final _pointsSkippedChannels = <String>{};
  // Widget subs (hype train, poll, prediction); cleared when session dies.
  final _widgetChannels = <String>{};
  // 403-refused widgets (not the broadcaster); never re-attempted.
  final _widgetSkippedChannels = <String>{};
  // user.whisper.message: active dies with session, refused with account.
  bool _whispersActive = false;
  bool _whispersInflight = false;
  bool _whispersRefused = false;

  /// Active channel.moderate v2; EventSub replaces IRC moderation echoes.
  bool isModerationActive(String channel) =>
      _moderationChannels.contains(channel);

  bool isAutomodActive(String channel) => _automodChannels.contains(channel);

  bool isFeedActive(String channel) => _feedChannels.contains(channel);

  bool isInboxActive(String channel) => _inboxChannels.contains(channel);

  bool isTrustActive(String channel) => _trustChannels.contains(channel);

  bool isPointsActive(String channel) => _pointsChannels.contains(channel);

  /// Active broadcaster-only widgets; EventSub events surface while live.
  bool isWidgetActive(String channel) => _widgetChannels.contains(channel);

  /// Whether any family holds a live subscription. Coverage only, never a gate.
  bool isAnyActive(String channel) =>
      _moderationChannels.contains(channel) ||
      _automodChannels.contains(channel) ||
      _feedChannels.contains(channel) ||
      _inboxChannels.contains(channel) ||
      _trustChannels.contains(channel) ||
      _pointsChannels.contains(channel) ||
      _widgetChannels.contains(channel);

  /// Whether Twitch refused or revoked moderation here (not a session blip).
  bool isModerationDenied(String channel) =>
      _moderationSkippedChannels.contains(channel);

  /// Session user owns this channel; gates widgets and Channel tab.
  bool isBroadcaster(String channel) =>
      session.userId != null &&
      session.userId == chat.channelFor(channel)?.info.broadcasterId;

  /// USERSTATE reports the user as moderator; survives subscription blips.
  bool isSelfModerator(String channel) => _selfModerator[channel] == true;

  /// Session state dies with the session; IRC fallback resumes until resubscribe.
  void clearSessionState() {
    _moderationChannels.clear();
    _automodChannels.clear();
    _feedChannels.clear();
    _inboxChannels.clear();
    _trustChannels.clear();
    _pointsChannels.clear();
    _widgetChannels.clear();
    _whispersActive = false;
  }

  /// 403 skips are account-scoped; a switch must not leak another account's refusal.
  void resetAccountScope() {
    _moderationSkippedChannels.clear();
    _automodSkippedChannels.clear();
    _feedSkippedChannels.clear();
    _inboxSkippedChannels.clear();
    _trustSkippedChannels.clear();
    _pointsSkippedChannels.clear();
    _widgetSkippedChannels.clear();
    _whispersRefused = false;
    for (final family in _families) {
      family.typeSkips.clear();
    }
    _selfModerator.clear();
    _roleRetriedAt.clear();
  }

  /// Drops per-channel state on leave; skip sets survive as account refusals.
  void forgetChannel(String channel) {
    _joined.remove(channel);
    _moderationChannels.remove(channel);
    _automodChannels.remove(channel);
    _feedChannels.remove(channel);
    _inboxChannels.remove(channel);
    _trustChannels.remove(channel);
    _pointsChannels.remove(channel);
    _widgetChannels.remove(channel);
    _selfModerator.remove(channel);
    _roleRetriedAt.remove(channel);
  }

  /// Applies the USERSTATE mod role; subscribes families, retries refused
  /// ones at most every [roleRetryInterval].
  void noteSelfModerator(String channel, bool moderator) {
    final wasModerator = _selfModerator[channel] ?? false;
    _selfModerator[channel] = moderator;
    if (!moderator) {
      if (_moderatorFamilies.any((f) => f.activeSet.contains(channel))) {
        dropModerator(channel);
      }
      return;
    }
    final channelUserId = chat.channelFor(channel)?.info.broadcasterId;
    if (channelUserId == null) return;
    if (!_moderationSkippedChannels.contains(channel)) {
      if (!wasModerator && _joined.contains(channel)) {
        _subscribeModerator(channel, channelUserId);
      }
      return;
    }
    final now = _now();
    final last = _roleRetriedAt[channel];
    if (wasModerator &&
        last != null &&
        now.difference(last) < roleRetryInterval) {
      return;
    }
    _roleRetriedAt[channel] = now;
    for (final family in _moderatorFamilies) {
      family.skipSet.remove(channel);
      family.typeSkips.remove(channel);
    }
    _subscribeModerator(channel, channelUserId);
  }

  void _subscribeModerator(String channel, String channelUserId) {
    if (session.userId == null) return;
    for (final family in _moderatorFamilies) {
      if (family.activeSet.contains(channel)) continue;
      unawaited(_subscribeFamily(channel, channelUserId, family));
    }
  }

  /// Drops moderator families on unmod/revoke; a later grant retries them.
  void dropModerator(String channel) {
    var changed = false;
    for (final family in _moderatorFamilies) {
      changed |= family.activeSet.remove(channel);
      family.skipSet.add(channel);
    }
    if (changed) chat.channelFor(channel)?.moderation.noteSubscribed();
  }

  /// Handles a revoked subscription.
  void handleRevocation(Map<String, dynamic> subscription) {
    final condition = subscription['condition'] as Map<String, dynamic>?;
    final moderatorId = condition?['moderator_user_id'];
    final broadcasterId = condition?['broadcaster_user_id'];
    // Revoked points/widgets stop counting as live; next resubscribe retries.
    if (moderatorId == null) {
      if (broadcasterId == null || broadcasterId != session.userId) return;
      final type = subscription['type'];
      for (final family in _families) {
        if (!family.broadcasterOnly) continue;
        if (!family.types.any((t) => t.$1 == type)) continue;
        for (final name in chat.names) {
          if (chat.channelFor(name)?.info.broadcasterId == broadcasterId) {
            family.activeSet.remove(name);
          }
        }
      }
      return;
    }
    if (moderatorId != session.userId) return;
    for (final name in chat.names) {
      if (chat.channelFor(name)?.info.broadcasterId == broadcasterId) {
        dropModerator(name);
      }
    }
  }

  Iterable<_TopicFamily> get _moderatorFamilies =>
      _families.where((f) => !f.broadcasterOnly);

  /// Subscribes the EventSub families for a joined channel.
  void subscribeChannel(String channelName, String channelUserId) {
    if (session.login == null || session.userId == null) return;
    _joined.add(channelName);
    unawaited(subscribeWhispers());
    // A run in flight for the same family drops out inside _subscribeFamily.
    for (final family in _families) {
      if (family.activeSet.contains(channelName)) continue;
      unawaited(_subscribeFamily(channelName, channelUserId, family));
    }
  }

  /// One row per family: types, success rule, and sets touched.
  late final _families = <_TopicFamily>[
    _TopicFamily(
      name: 'subscribeModeration',
      types: const [('channel.moderate', '2')],
      success: _TopicSuccess.any,
      skipSet: _moderationSkippedChannels,
      activeSet: _moderationChannels,
    ),
    _TopicFamily(
      name: 'subscribeAutomod',
      types: const [
        ('automod.message.hold', '2'),
        ('automod.message.update', '2'),
      ],
      success: _TopicSuccess.all,
      skipSet: _automodSkippedChannels,
      activeSet: _automodChannels,
    ),
    _TopicFamily(
      name: 'subscribeFeed',
      types: const [
        ('channel.shield_mode.begin', '1'),
        ('channel.shield_mode.end', '1'),
        ('channel.shoutout.create', '1'),
        ('channel.shoutout.receive', '1'),
        ('channel.warning.send', '1'),
        ('channel.warning.acknowledge', '1'),
      ],
      success: _TopicSuccess.any,
      skipSet: _feedSkippedChannels,
      activeSet: _feedChannels,
    ),
    _TopicFamily(
      name: 'subscribeInbox',
      types: const [
        ('channel.unban_request.create', '1'),
        ('channel.unban_request.resolve', '1'),
        ('automod.terms.update', '1'),
      ],
      success: _TopicSuccess.any,
      skipSet: _inboxSkippedChannels,
      activeSet: _inboxChannels,
    ),
    _TopicFamily(
      name: 'subscribeTrust',
      types: const [
        ('automod.settings.update', '1'),
        ('channel.suspicious_user.message', '1'),
        ('channel.suspicious_user.update', '1'),
      ],
      success: _TopicSuccess.any,
      skipSet: _trustSkippedChannels,
      activeSet: _trustChannels,
    ),
    _TopicFamily(
      name: 'subscribePoints',
      types: const [
        ('channel.channel_points_custom_reward.add', '1'),
        ('channel.channel_points_custom_reward.update', '1'),
        ('channel.channel_points_custom_reward.remove', '1'),
        ('channel.channel_points_custom_reward_redemption.add', '1'),
        ('channel.channel_points_custom_reward_redemption.update', '1'),
      ],
      success: _TopicSuccess.any,
      skipSet: _pointsSkippedChannels,
      activeSet: _pointsChannels,
      broadcasterOnly: true,
    ),
    _TopicFamily(
      name: 'subscribeWidgets',
      types: const [
        ('channel.hype_train.begin', '2'),
        ('channel.hype_train.progress', '2'),
        ('channel.hype_train.end', '2'),
        ('channel.poll.begin', '1'),
        ('channel.poll.progress', '1'),
        ('channel.poll.end', '1'),
        ('channel.prediction.begin', '1'),
        ('channel.prediction.progress', '1'),
        ('channel.prediction.lock', '1'),
        ('channel.prediction.end', '1'),
      ],
      success: _TopicSuccess.all,
      skipSet: _widgetSkippedChannels,
      activeSet: _widgetChannels,
      broadcasterOnly: true,
      notify: false,
      failFast: true,
    ),
  ];

  /// Waits for [minSubscribeGap] since the previous create.
  Future<void> _takeSubscribeSlot() {
    final next = _subscribeSlot.then((_) => _paceSubscribe());
    _subscribeSlot = next;
    return next;
  }

  Future<void> _paceSubscribe() async {
    final last = _lastSubscribeAt;
    if (last != null) {
      final wait = minSubscribeGap - _now().difference(last);
      if (wait > Duration.zero) await _delay(wait);
    }
    _lastSubscribeAt = _now();
  }

  /// Runs one family's Helix calls, at most once; a 403 dooms the rest.
  Future<void> _subscribeFamily(
    String channelName,
    String channelUserId,
    _TopicFamily family,
  ) async {
    // Reserved before await; racing join and connect must not double-subscribe.
    if (!family.inflight.add(channelName)) return;
    var rerun = false;
    try {
      final auth = twitchAuth;
      if (!auth.isConfigured || session.userId == null) return;
      if (family.broadcasterOnly && session.userId != channelUserId) return;
      // Moderator families wait for the USERSTATE role; probing draws a 403 per family.
      if (!family.broadcasterOnly &&
          session.userId != channelUserId &&
          _selfModerator[channelName] != true) {
        return;
      }
      if (family.skipSet.contains(channelName)) return;
      // Bounds the wait (~3s) for the websocket session to appear.
      for (int attempt = 0; attempt < 3; attempt++) {
        final sessionId = eventSub.sessionId;
        if (sessionId == null) {
          await Future.delayed(const Duration(seconds: 1));
          continue;
        }
        if (attempt > 0) await Future.delayed(const Duration(seconds: 1));
        var subscribed = 0;
        var failed = false;
        final typeSkips = family.typeSkips[channelName] ?? const {};
        for (final (type, version) in family.types) {
          // A 403 on one dooms the rest.
          if (family.skipSet.contains(channelName)) break;
          if (typeSkips.contains(type)) continue;
          await _takeSubscribeSlot();
          final ok = await twitchApi.createEventSubSubscription(
            auth: auth,
            sessionId: sessionId,
            type: type,
            version: version,
            condition: family.broadcasterOnly
                ? {'broadcaster_user_id': channelUserId}
                : {
                    'broadcaster_user_id': channelUserId,
                    'moderator_user_id': session.userId!,
                  },
          );
          if (ok) {
            subscribed++;
            continue;
          }
          if (twitchApi.lastErrorStatus == 403) {
            logDebug(
              '[ChatConn] $type refused for $channelName (${twitchApi.lastError ?? "403"})',
            );
            // First 403 reads as no role and dooms the family; a later one
            // is that type alone (missing scope).
            if (subscribed == 0) {
              family.skipSet.add(channelName);
              break;
            }
            family.typeSkips.putIfAbsent(channelName, () => {}).add(type);
            continue;
          }
          logDebug(
            '[ChatConn] $type subscription failed for $channelName (${twitchApi.lastError ?? "unknown"})',
          );
          if (family.failFast) {
            failed = true;
            break;
          }
        }
        if (chat.channelFor(channelName) == null) return;
        // Session changed mid-run; resubscribe reruns for it.
        if (eventSub.sessionId != sessionId) {
          rerun = true;
          return;
        }
        final complete =
            !failed &&
            (family.success == _TopicSuccess.all
                ? subscribed ==
                      family.types.length -
                          (family.typeSkips[channelName]?.length ?? 0)
                : subscribed > 0);
        if (complete) {
          family.activeSet.add(channelName);
          // Wake Mod View so new rows appear without waiting for chat.
          if (family.notify) {
            chat.channelFor(channelName)?.moderation.noteSubscribed();
          }
        }
        return;
      }
    } catch (_) {
      logDebug('[ChatConn] ${family.name} failed for $channelName');
    } finally {
      family.inflight.remove(channelName);
      if (rerun) {
        unawaited(_subscribeFamily(channelName, channelUserId, family));
      }
    }
  }

  /// Subscribes user.whisper.message once per session; first caller with user and session wins.
  Future<void> subscribeWhispers() async {
    final uid = session.userId;
    if (uid == null || _whispersActive || _whispersRefused) return;
    if (_whispersInflight || !twitchAuth.isConfigured) return;
    _whispersInflight = true;
    try {
      // Bounds the wait for the websocket session.
      for (var attempt = 0; attempt < 3; attempt++) {
        final sessionId = eventSub.sessionId;
        if (sessionId == null) {
          await Future.delayed(const Duration(seconds: 1));
          continue;
        }
        await _takeSubscribeSlot();
        final ok = await twitchApi.createEventSubSubscription(
          auth: twitchAuth,
          sessionId: sessionId,
          type: 'user.whisper.message',
          version: '1',
          condition: {'user_id': uid},
        );
        if (session.userId != uid || eventSub.sessionId != sessionId) return;
        if (ok) {
          _whispersActive = true;
        } else {
          final status = twitchApi.lastErrorStatus;
          logDebug(
            '[ChatConn] user.whisper.message failed (${twitchApi.lastError ?? status})',
          );
          if (status == 401 || status == 403) _whispersRefused = true;
        }
        return;
      }
    } catch (_) {
      logDebug('[ChatConn] subscribeWhispers failed');
    } finally {
      _whispersInflight = false;
    }
  }

  /// Re-creates session subscriptions after a new session; serializes
  /// channels on the pacing cadence so reconnects stay under quota.
  void resubscribeEventSubChannels(List<String> channels) {
    final uid = session.userId;
    if (uid == null) return;
    _resubTail = _resubTail.then((_) => _runResubscribe(channels, uid));
  }

  Future<void> _resubTail = Future.value();

  Future<void> _runResubscribe(List<String> channels, String uid) async {
    await subscribeWhispers();
    var first = true;
    for (final channel in channels) {
      final channelUserId = chat.channelFor(channel)?.info.broadcasterId;
      if (channelUserId == null) continue;
      // Stagger channels; the per-create slot paces further.
      if (first) {
        first = false;
      } else {
        await _delay(resubscribeStagger);
      }
      _joined.add(channel);
      for (final family in _families) {
        if (family.broadcasterOnly && uid != channelUserId) continue;
        if (family.activeSet.contains(channel)) continue;
        await _subscribeFamily(channel, channelUserId, family);
      }
    }
  }
}

/// When a topic family counts as subscribed.
enum _TopicSuccess {
  /// Every type must succeed.
  all,

  /// At least one type must succeed.
  any,
}

/// One subscription-table row: Helix types, success rule, sets touched.
class _TopicFamily {
  _TopicFamily({
    required this.name,
    required this.types,
    required this.success,
    required this.skipSet,
    required this.activeSet,
    this.broadcasterOnly = false,
    this.notify = true,
    this.failFast = false,
  });

  /// Log label for the catch line.
  final String name;
  final List<(String, String)> types;
  final _TopicSuccess success;
  final Set<String> skipSet;
  final Set<String> activeSet;

  /// Per channel, types a 403 rejected after a sibling succeeded.
  final Map<String, Set<String>> typeSkips = {};

  /// Channels with a subscribe run in flight.
  final Set<String> inflight = {};

  /// True for points/widgets: broadcaster-only gate, no Helix calls otherwise.
  final bool broadcasterOnly;

  /// Whether success wakes the Mod View. False for widgets.
  final bool notify;

  /// Whether any failure aborts the family. True for widgets.
  final bool failFast;
}
