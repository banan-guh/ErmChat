import 'dart:async';

import '../chat/chat.dart';
import '../client/session.dart';
import '../services/twitch_api.dart';
import '../services/twitch_auth.dart';
import '../util/log.dart';
import 'transport/connection.dart';

/// Owns the EventSub subscription lifecycle: the per-family active/skip sets,
/// the seven subscribe paths, resubscribe, and the gate predicates.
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

  /// Delay between channels in a serialized resubscribe, so a reconnect
  /// edge does not fire every channel's Helix batch at once.
  final Duration resubscribeStagger;

  /// Default stagger between resubscribed channels.
  static const defaultResubscribeStagger = Duration(milliseconds: 75);

  /// Test seam for the pacing wait; production waits for real.
  final Future<void> Function(Duration) _delay;

  /// How often a mod whose families Twitch keeps refusing retries them.
  static const roleRetryInterval = Duration(minutes: 10);

  /// Minimum gap between EventSub subscription creates. Real Helix calls
  /// take longer than this, so the wait only bites when many channels
  /// reconnect at once; it holds the burst under Twitch's 800/min quota.
  static const minSubscribeGap = Duration(milliseconds: 100);

  // Serializes concurrent subscription creates onto one cadence: every
  // family path takes a slot here before each Helix create, so a channel
  // join and a reconnect edge cannot stack their calls in the same second.
  Future<void> _subscribeSlot = Future.value();
  DateTime? _lastSubscribeAt;

  // Last role USERSTATE reported per channel, and when a refused family was
  // last retried for it.
  final _selfModerator = <String, bool>{};
  final _roleRetriedAt = <String, DateTime>{};

  // Channels whose families a join or resubscribe has asked for, so a mod
  // role reported after the join still subscribes the moderator ones.
  final _joined = <String>{};

  final TwitchApi twitchApi;
  final TwitchAuth twitchAuth;
  final Session session;
  final Chat chat;
  final EventSubService eventSub;

  // Channels with an active channel.moderate v2 subscription. While present,
  // moderation system messages come from EventSub (richer data) instead of
  // IRC CLEARCHAT/CLEARMSG.
  final _moderationChannels = <String>{};
  // Channels where the channel.moderate v2 subscription was rejected with a 403
  // (not a moderator). Persists across EventSub session reconnects so we don't
  // re-attempt (and re-log) the subscription on every reconnect for the current
  // account.
  final _moderationSkippedChannels = <String>{};
  // Same pair for the AutoMod queue (automod.message.hold/update v2): the
  // 403 skip persists per account, the active set dies with the session.
  final _automodChannels = <String>{};
  final _automodSkippedChannels = <String>{};
  // Same pair for the mod feed (shield begin/end, shoutout create/receive,
  // warning send/acknowledge): moderator-scoped complements to
  // channel.moderate that carry genuinely new information.
  final _feedChannels = <String>{};
  final _feedSkippedChannels = <String>{};
  // Same pair for the inbox (unban request create/resolve, public AutoMod
  // term updates): drives inbox/terms tab reloads.
  final _inboxChannels = <String>{};
  final _inboxSkippedChannels = <String>{};
  // Same pair for trust (AutoMod settings updates, suspicious user
  // message/update): drives the Setup tab and the flagged-user context.
  final _trustChannels = <String>{};
  final _trustSkippedChannels = <String>{};
  // Same pair for points (custom reward add/update/remove, redemption
  // add/update): drives the Channel tab queue. Broadcaster-only and isolated
  // from the widget subs: a non-monetized channel fails these without
  // affecting hype train/poll/prediction.
  final _pointsChannels = <String>{};
  final _pointsSkippedChannels = <String>{};
  // Channels with an active hype train / poll / prediction widget subscription
  // (broadcaster-only widgets row). Same lifecycle as
  // _moderationChannels: cleared when the EventSub session dies.
  final _widgetChannels = <String>{};
  // Channels where the widget subscriptions were rejected with a 403 (not the
  // broadcaster). Persists so we don't re-attempt doomed subscriptions.
  final _widgetSkippedChannels = <String>{};
  // The account's user.whisper.message subscription: active dies with the
  // session, refused (a token without the whisper scope) with the account.
  bool _whispersActive = false;
  bool _whispersInflight = false;
  bool _whispersRefused = false;

  /// Whether the EventSub channel.moderate v2 subscription is active for a
  /// channel; while it is, IRC moderation echoes and room-mode NOTICEs are
  /// suppressed in favor of the richer EventSub copies.
  bool isModerationActive(String channel) =>
      _moderationChannels.contains(channel);

  /// Whether the AutoMod queue subscriptions are active for a channel.
  bool isAutomodActive(String channel) => _automodChannels.contains(channel);

  /// Whether the mod-feed subscriptions are active for a channel.
  bool isFeedActive(String channel) => _feedChannels.contains(channel);

  /// Whether the inbox subscriptions are active for a channel.
  bool isInboxActive(String channel) => _inboxChannels.contains(channel);

  /// Whether the trust subscriptions are active for a channel.
  bool isTrustActive(String channel) => _trustChannels.contains(channel);

  /// Whether the points subscriptions are active for a channel.
  bool isPointsActive(String channel) => _pointsChannels.contains(channel);

  /// Whether the broadcaster-only widget subscriptions are active for a
  /// channel; while they are, EventSub hype train/poll/prediction events are
  /// surfaced instead of being dropped as unsolicited.
  bool isWidgetActive(String channel) => _widgetChannels.contains(channel);

  /// Whether any EventSub family holds a live subscription for a channel.
  /// Coverage only, never an ingest gate: each event still needs its own
  /// family's subscription to arrive at all.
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

  /// Whether the session user owns this channel. Broadcaster-only widgets
  /// and the Channel tab gate on this, not on moderator status.
  bool isBroadcaster(String channel) =>
      session.userId != null &&
      session.userId == chat.channelFor(channel)?.info.broadcasterId;

  /// Whether the channel's USERSTATE reports the user as a moderator there.
  /// Independent of EventSub, so it survives a moderation subscription blip.
  bool isSelfModerator(String channel) => _selfModerator[channel] == true;

  /// Session-scoped subscription state dies with the EventSub session; IRC
  /// fallback resumes until [resubscribeEventSubChannels] runs again.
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

  /// 403 skip sets are account-scoped: a non-mod account's rejection must not
  /// permanently disable moderation/widgets for a mod account on the same
  /// channel after a switch.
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

  /// Drops per-channel subscription state (channel left). Skip sets survive:
  /// they record the account's rejection, which a rejoin would hit again.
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

  /// Applies the user's role from a channel USERSTATE. The moderator
  /// families wait for it, so a role reported after the join subscribes
  /// them. Losing mod drops them; gaining it again retries families a 403
  /// or drop skipped. A mod Twitch still refuses (a missing scope, a role
  /// change Twitch has not caught up on) retries on later USERSTATEs, at
  /// most every [roleRetryInterval], since one arrives after every own
  /// message.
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

  /// Drops the moderator families for [channel] (unmodded or revoked) and
  /// marks them skipped, so a later mod grant retries them.
  void dropModerator(String channel) {
    var changed = false;
    for (final family in _moderatorFamilies) {
      changed |= family.activeSet.remove(channel);
      family.skipSet.add(channel);
    }
    if (changed) chat.channelFor(channel)?.moderation.noteSubscribed();
  }

  /// Handles a revoked subscription from the EventSub socket.
  void handleRevocation(Map<String, dynamic> subscription) {
    final condition = subscription['condition'] as Map<String, dynamic>?;
    final moderatorId = condition?['moderator_user_id'];
    final broadcasterId = condition?['broadcaster_user_id'];
    // Points and widgets carry no moderator: a revoked one only stops
    // counting as live, so the next session's resubscribe tries again.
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
    // Guard like resubscribeEventSubChannels; a run already in flight for the
    // same family drops out inside _subscribeFamily.
    for (final family in _families) {
      if (family.activeSet.contains(channelName)) continue;
      unawaited(_subscribeFamily(channelName, channelUserId, family));
    }
  }

  /// One row per family: types, condition scope, success rule, and the sets
  /// it touches. The rows keep each family's exact success rule and skip
  /// behavior.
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

  /// Waits until [minSubscribeGap] has passed since the previous
  /// subscription create. Concurrent families chain onto [_subscribeSlot],
  /// so the gap holds no matter which path subscribed.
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

  /// Runs one family's subscriptions: moderator- or broadcaster-scoped Helix
  /// calls, attempted at most once. A 403 on one type dooms the rest.
  Future<void> _subscribeFamily(
    String channelName,
    String channelUserId,
    _TopicFamily family,
  ) async {
    // Reserved before any await: a join and a connected edge racing here
    // must not both subscribe the same channel and family.
    if (!family.inflight.add(channelName)) return;
    var rerun = false;
    try {
      final auth = twitchAuth;
      if (!auth.isConfigured || session.userId == null) return;
      if (family.broadcasterOnly && session.userId != channelUserId) return;
      // Moderator families wait for USERSTATE to report the role; the
      // owner needs none. Probing every channel draws a 403 per family
      // wherever the user is not a mod.
      if (!family.broadcasterOnly &&
          session.userId != channelUserId &&
          _selfModerator[channelName] != true) {
        return;
      }
      if (family.skipSet.contains(channelName)) return;
      // Not a retry loop: the subscription is attempted at most once. The
      // loop only bounds the wait (~3s) for the EventSub websocket session
      // to appear; a session that never shows up just skips this channel.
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
          // A 403 on one dooms the rest; skip the doomed calls.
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
            // A first 403 reads as no role in this channel, which dooms the
            // family. One after a success is that type alone (a missing
            // scope), so its siblings keep working across reconnects.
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
        // The session changed mid-run and took these subscriptions with it;
        // its resubscribe found this run in flight, so run again for it.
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
          // The Mod View snapshots mod state at build; wake it so the new
          // rows appear without waiting for the next chat event.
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

  /// Subscribes user.whisper.message for the session user, once per
  /// EventSub session. Whispers need no channel, so every join and session
  /// edge asks, and the first one with a user and a session wins.
  Future<void> subscribeWhispers() async {
    final uid = session.userId;
    if (uid == null || _whispersActive || _whispersRefused) return;
    if (_whispersInflight || !twitchAuth.isConfigured) return;
    _whispersInflight = true;
    try {
      // Bounds the wait for the websocket session, like _subscribeFamily.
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

  /// Re-creates the session-scoped EventSub subscriptions after a new session
  /// comes up (session_reconnect / keepalive reconnect). Skip sets and the
  /// already-subscribed sets are respected by the per-channel methods. Runs
  /// channels and families serially on the shared pacing cadence, so a
  /// many-channel reconnect cannot burst past the 800/min quota; overlapping
  /// edges queue behind the run in flight instead of piling up.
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
      // Stagger channels so a reconnect edge does not fire every
      // channel's Helix batch at once; the per-create slot paces further.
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

/// One row of the subscription table: the Helix types, the condition scope,
/// the rule that activates the family, and the sets it touches.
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

  /// Log label for the catch line (subscribeModeration, ...).
  final String name;
  final List<(String, String)> types;
  final _TopicSuccess success;
  final Set<String> skipSet;
  final Set<String> activeSet;

  /// Per channel, the types a 403 rejected after a sibling succeeded. Like
  /// [skipSet] they last for the account.
  final Map<String, Set<String>> typeSkips = {};

  /// Channels with a subscribe run in progress.
  final Set<String> inflight = {};

  /// True for points/widgets: broadcaster-only condition plus an upfront
  /// broadcaster gate so other channels fire no Helix calls.
  final bool broadcasterOnly;

  /// Whether success wakes the Mod View. False for widgets.
  final bool notify;

  /// Whether any failure aborts the family. True for widgets.
  final bool failFast;
}
