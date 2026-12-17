import '../../models/point_rewards.dart';
import '../../models/twitch_message.dart' show EmotePosition;

/// channel.moderate v2 action. [unknown] is forward compatibility: the raw
/// wire string lives on [ModerationEvent.rawAction].
enum ModerationAction {
  ban,
  unban,
  timeout,
  untimeout,
  mod,
  unmod,
  vip,
  unvip,
  warn,
  delete,
  slow,
  slowOff,
  followers,
  followersOff,
  emoteOnly,
  emoteOnlyOff,
  subscribers,
  subscribersOff,
  uniqueChat,
  uniqueChatOff,
  raid,
  unraid,
  clear,
  addBlockedTerm,
  removeBlockedTerm,
  addPermittedTerm,
  removePermittedTerm,
  approveUnbanRequest,
  denyUnbanRequest,
  unknown,
}

/// Shoutout direction. [unknown] keeps the raw wire on [ShoutoutEvent.rawKind].
enum ShoutoutKind { create, receive, unknown }

/// Warning lifecycle stage. [unknown] keeps the raw wire on [WarningEvent.rawKind].
enum WarningKind { send, acknowledge, unknown }

/// Unban request stage. [unknown] keeps the raw wire on [UnbanRequestEvent.rawKind].
enum UnbanRequestKind { create, resolve, unknown }

/// Public term-list change. [unknown] keeps the raw wire on [AutomodTermsEvent.rawAction].
enum AutomodTermsAction { add, remove, unknown }

/// Suspicious-user stage. [unknown] keeps the raw wire on [SuspiciousUserEvent.rawKind].
enum SuspiciousUserKind { message, update, unknown }

/// Custom reward change. [unknown] keeps the raw wire on [PointRewardEvent.rawKind].
enum PointRewardKind { add, update, remove, unknown }

/// Redemption change. [unknown] keeps the raw wire on [PointRedemptionEvent.rawKind].
enum PointRedemptionKind { add, update, unknown }

/// Hype train stage. [unknown] keeps the raw wire on [HypeTrainEvent.rawKind].
enum HypeTrainKind { begin, progress, end, unknown }

/// Poll stage. [unknown] keeps the raw wire on [PollEvent.rawKind].
enum PollKind { begin, progress, end, unknown }

/// Prediction stage. [unknown] keeps the raw wire on [PredictionEvent.rawKind].
enum PredictionKind { begin, progress, lock, end, unknown }

/// A channel.moderate v2 event. [action] is ban, timeout, delete, mod, etc.
/// Mode toggles (slow, followers, ...) and term decisions carry no target;
/// term actions carry [terms]; everything else follows the old fields.
class ModerationEvent {
  final String channel;
  final ModerationAction action;

  /// Wire action; feeds the string-based activity model.
  final String rawAction;
  final String moderatorName;

  /// Target's login, the identity key for bans, warnings and roster edits.
  final String? targetLogin;

  /// Target's display name, for formatted copy only.
  final String? targetName;
  final String? reason;
  final int? durationSeconds;
  final String? messageId;
  final String? messageBody;
  final List<String> terms;

  ModerationEvent({
    required this.channel,
    required this.action,
    required this.rawAction,
    required this.moderatorName,
    this.targetLogin,
    this.targetName,
    this.reason,
    this.durationSeconds,
    this.messageId,
    this.messageBody,
    this.terms = const [],
  });
}

/// An AutoMod queue event. [status] is held (new) or the resolution that
/// removed it from the queue: approved, denied, expired.
class AutomodHeldEvent {
  final String channel;
  final String messageId;
  final String userLogin;
  final String text;
  final String category;
  final String status;

  /// When Twitch held the message; null on older payloads.
  final DateTime? heldAt;

  AutomodHeldEvent({
    required this.channel,
    required this.messageId,
    required this.userLogin,
    required this.text,
    required this.category,
    required this.status,
    this.heldAt,
  });
}

/// A whisper to the session user (user.whisper.message).
class WhisperEvent {
  final String whisperId;
  final String fromUserId;
  final String fromLogin;
  final String fromName;
  final String text;

  WhisperEvent({
    required this.whisperId,
    required this.fromUserId,
    required this.fromLogin,
    required this.fromName,
    required this.text,
  });
}

/// A shield mode toggle. [active] is true on begin, false on end.
class ShieldModeEvent {
  final String channel;
  final bool active;
  final String moderatorName;

  ShieldModeEvent({required this.channel, required this.active, required this.moderatorName});
}

/// A shoutout. [kind] is create (this channel shouted someone out) or
/// receive (this channel was shouted out).
class ShoutoutEvent {
  final String channel;
  final ShoutoutKind kind;

  /// Wire kind.
  final String rawKind;
  final String fromLogin;
  final String toLogin;
  final String moderatorName;

  ShoutoutEvent({
    required this.channel,
    required this.kind,
    required this.rawKind,
    required this.fromLogin,
    required this.toLogin,
    required this.moderatorName,
  });
}

/// A warning lifecycle event. [kind] is send or acknowledge.
class WarningEvent {
  final String channel;
  final WarningKind kind;

  /// Wire kind.
  final String rawKind;
  final String moderatorName;
  final String userLogin;
  final String? reason;

  WarningEvent({
    required this.channel,
    required this.kind,
    required this.rawKind,
    required this.moderatorName,
    required this.userLogin,
    this.reason,
  });
}

/// An unban request event. [kind] is create or resolve.
class UnbanRequestEvent {
  final String channel;
  final UnbanRequestKind kind;

  /// Wire kind.
  final String rawKind;
  final String userLogin;
  final String moderatorName;
  final String? resolutionText;

  UnbanRequestEvent({
    required this.channel,
    required this.kind,
    required this.rawKind,
    required this.userLogin,
    required this.moderatorName,
    this.resolutionText,
  });
}

/// A public AutoMod terms change. Private-term changes never arrive.
class AutomodTermsEvent {
  final String channel;

  /// add or remove.
  final AutomodTermsAction action;

  /// Wire action.
  final String rawAction;

  /// blocked or permitted.
  final String list;
  final List<String> terms;
  final String moderatorName;

  AutomodTermsEvent({
    required this.channel,
    required this.action,
    required this.rawAction,
    required this.list,
    required this.terms,
    required this.moderatorName,
  });
}

/// An AutoMod settings change.
class AutomodSettingsEvent {
  final String channel;
  final String moderatorName;

  AutomodSettingsEvent({required this.channel, required this.moderatorName});
}

/// A suspicious-user sighting or flag change. [kind] is message or update.
class SuspiciousUserEvent {
  final String channel;
  final SuspiciousUserKind kind;

  /// Wire kind.
  final String rawKind;
  final String userLogin;
  final String status;
  final List<String> types;
  final String? banEvasion;
  final List<String> sharedBanChannelIds;
  final String moderatorName;

  SuspiciousUserEvent({
    required this.channel,
    required this.kind,
    required this.rawKind,
    required this.userLogin,
    required this.status,
    this.types = const [],
    this.banEvasion,
    this.sharedBanChannelIds = const [],
    required this.moderatorName,
  });
}

/// A custom reward change. [kind] is add, update, or remove.
class PointRewardEvent {
  final String channel;
  final PointRewardKind kind;

  /// Wire kind.
  final String rawKind;
  final PointReward reward;

  PointRewardEvent({required this.channel, required this.kind, required this.rawKind, required this.reward});
}

/// A custom-reward redemption. [kind] is add or update.
class PointRedemptionEvent {
  final String channel;
  final PointRedemptionKind kind;

  /// Wire kind.
  final String rawKind;
  final PointRedemption redemption;

  PointRedemptionEvent({required this.channel, required this.kind, required this.rawKind, required this.redemption});
}

/// A hype train event. [kind] is begin, progress, or end.
class HypeTrainEvent {
  final String channel;
  final HypeTrainKind kind;

  /// Wire kind.
  final String rawKind;
  final int level;

  /// Points into the current level, out of [goal].
  final int progress;
  final int goal;

  /// Points across the whole train.
  final int total;
  final DateTime? expiresAt;
  final List<HypeTrainContribution> topContributions;

  HypeTrainEvent({
    required this.channel,
    required this.kind,
    required this.rawKind,
    required this.level,
    required this.progress,
    required this.goal,
    required this.total,
    this.expiresAt,
    this.topContributions = const [],
  });

  HypeTrainEvent withExpiresAt(DateTime? expiresAt) => HypeTrainEvent(
    channel: channel,
    kind: kind,
    rawKind: rawKind,
    level: level,
    progress: progress,
    goal: goal,
    total: total,
    expiresAt: expiresAt,
    topContributions: topContributions,
  );
}

class HypeTrainContribution {
  final String userName;
  final String type;
  final int total;

  HypeTrainContribution({required this.userName, required this.type, required this.total});
}

/// A pinned chat message (PubSub `pinned-chat-updates-v1`, or Helix
/// `chat/pins`). [removed] is an unpin, and with an empty [id] means the
/// channel has no pin; [endsAt] is when a timed pin lapses on its own.
class PinnedMessageEvent {
  final String channel;

  /// Pin id, shared by the pin and its unpin.
  final String id;

  /// The pinned chat message's own id, which Helix unpins by.
  final String messageId;
  final String senderName;

  /// Sender's Twitch id, for their personal 7TV emotes.
  final String senderId;

  /// Sender's chat color (hex), null when unknown.
  final String? senderColor;
  final String text;

  /// Twitch emotes in [text]; third-party ones resolve at render.
  final List<EmotePosition> emotes;
  final String pinnedBy;
  final DateTime? endsAt;
  final bool removed;

  PinnedMessageEvent({
    required this.channel,
    required this.id,
    this.messageId = '',
    this.senderName = '',
    this.senderId = '',
    this.senderColor,
    this.text = '',
    this.emotes = const [],
    this.pinnedBy = '',
    this.endsAt,
    this.removed = false,
  });

  /// The Helix pin [json] for [channel]. Helix has no pin id, so the
  /// message id stands in for it.
  factory PinnedMessageEvent.fromHelix(String channel, Map<String, dynamic> json) {
    final message = json['message'];
    final text = message is Map ? message['text'] as String? ?? '' : '';
    final emotes = <EmotePosition>[];
    var at = 0;
    final fragments = message is Map ? message['fragments'] : null;
    for (final f in fragments is List ? fragments : const []) {
      if (f is! Map) continue;
      final part = f['text'] as String? ?? '';
      final emote = f['emote'];
      final id = emote is Map ? emote['id'] as String? : null;
      if (f['type'] == 'emote' && id != null && part.isNotEmpty) {
        emotes.add(EmotePosition(emoteId: id, startIndex: at, endIndex: at + part.length, emoteCode: part));
      }
      at += part.length;
    }
    final messageId = json['message_id'] as String? ?? '';
    final endsAt = json['ends_at'] as String?;
    return PinnedMessageEvent(
      channel: channel,
      id: messageId,
      messageId: messageId,
      senderName: json['sender_user_name'] as String? ?? json['sender_user_login'] as String? ?? '',
      senderId: json['sender_user_id'] as String? ?? '',
      text: text,
      emotes: at == text.length ? emotes : const [],
      pinnedBy: json['pinned_by_user_name'] as String? ?? json['pinned_by_user_login'] as String? ?? '',
      endsAt: endsAt == null || endsAt.isEmpty ? null : DateTime.tryParse(endsAt),
    );
  }

  PinnedMessageEvent withSenderColor(String? color) => PinnedMessageEvent(
    channel: channel,
    id: id,
    messageId: messageId,
    senderName: senderName,
    senderId: senderId,
    senderColor: color,
    text: text,
    emotes: emotes,
    pinnedBy: pinnedBy,
    endsAt: endsAt,
    removed: removed,
  );
}

/// A channel poll event. [kind] is begin, progress, or end.
class PollEvent {
  final String channel;
  final PollKind kind;

  /// Wire kind.
  final String rawKind;
  final String title;
  final List<PollChoice> choices;
  final String status;

  PollEvent({
    required this.channel,
    required this.kind,
    required this.rawKind,
    required this.title,
    required this.choices,
    required this.status,
  });
}

class PollChoice {
  final String title;
  final int votes;

  PollChoice({required this.title, required this.votes});
}

/// A channel prediction event. [kind] is begin, progress, lock, or end.
class PredictionEvent {
  final String channel;
  final PredictionKind kind;

  /// Wire kind.
  final String rawKind;
  final String title;
  final List<PredictionOutcome> outcomes;
  final String status;

  PredictionEvent({
    required this.channel,
    required this.kind,
    required this.rawKind,
    required this.title,
    required this.outcomes,
    required this.status,
  });
}

class PredictionOutcome {
  final String title;
  final int users;
  final int channelPoints;

  PredictionOutcome({required this.title, required this.users, required this.channelPoints});
}
