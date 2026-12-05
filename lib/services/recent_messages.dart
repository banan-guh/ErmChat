import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../l10n/l10n.dart';
import '../util/mod_activity_format.dart' show banNoticeText;
import '../util/constants.dart';
import '../util/prefs.dart';
import '../util/settings.dart';
import '../models/twitch_message.dart';
import '../color_utils.dart';
import '../util/fake_history.dart';
import '../util/log.dart';
import '../irc/decode/codec.dart'
    show parseIrcBadges, parseIrcChatMessage, parseIrcEmotePositions;
import '../irc/decode/copy.dart'
    show buildUserNoticeText, userNoticeAccent, userNoticeLabelId;
import '../irc/message.dart' show IrcMessage, parseIrcMessage;
import '../util/data_usage.dart';
import '../util/signal.dart';

/// Fetch failure. [definitive] = per-channel, no failover helps.
class RecentMessagesException implements Exception {
  RecentMessagesException(this.message, {this.definitive = false});

  final String message;
  final bool definitive;

  @override
  String toString() => message;
}

/// One decoded history response; [note] is the informational error text.
typedef HistoryBatch = ({
  List<TwitchMessage> messages,
  bool joined,
  String? note,
});

/// A channel whose history came from the fallback provider.
typedef RecentMessagesFallback = ({String channel, String provider});

/// A channel served stale history while its provider is not joined.
typedef RecentMessagesRecovery = ({String channel, String provider});

/// Recent-messages backend selector.
enum RecentMessagesMode { auto, robotty, zneix, custom }

/// Provider selection and failover order.
class RecentMessagesConfig {
  RecentMessagesConfig({this.mode = RecentMessagesMode.auto, this.customUrl})
    : assert(
        mode != RecentMessagesMode.custom || (customUrl?.isNotEmpty == true),
        'custom mode requires a non-empty customUrl',
      );

  final RecentMessagesMode mode;

  /// Base URL for [RecentMessagesMode.custom] (no trailing path).
  final String? customUrl;

  /// Ordered failover URLs.
  List<String> get providers {
    switch (mode) {
      case RecentMessagesMode.auto:
        return const [
          RecentMessagesService._baseUrl,
          RecentMessagesService._mirrorBaseUrl,
        ];
      case RecentMessagesMode.robotty:
        return const [RecentMessagesService._baseUrl];
      case RecentMessagesMode.zneix:
        return const [RecentMessagesService._mirrorBaseUrl];
      case RecentMessagesMode.custom:
        return [customUrl!];
    }
  }

  static RecentMessagesConfig fromPrefs(Prefs prefs) {
    final modeStr = Settings.recentMessagesMode.value;
    final mode = RecentMessagesMode.values.firstWhere(
      (e) => e.name == modeStr,
      orElse: () => RecentMessagesMode.auto,
    );
    final customUrl = prefs.recentMessagesCustomUrl;
    // Custom with no URL is invalid and behaves as Auto.
    if (mode == RecentMessagesMode.custom &&
        (customUrl == null || customUrl.isEmpty)) {
      return RecentMessagesConfig();
    }
    return RecentMessagesConfig(mode: mode, customUrl: customUrl);
  }

  Future<void> toPrefs(Prefs prefs) async {
    await Settings.recentMessagesMode.set(mode.name);
    if (customUrl != null && customUrl!.isNotEmpty) {
      await prefs.setRecentMessagesCustomUrl(customUrl!);
    } else {
      await prefs.removeRecentMessagesCustomUrl();
    }
  }
}

class RecentMessagesService {
  static const _baseUrl =
      'https://recent-messages.robotty.de/api/v2/recent-messages';
  // Mirror of robotty; fallback on 5xx/network error or stale response.
  static const _mirrorBaseUrl =
      'https://recent-messages.zneix.eu/api/v2/recent-messages';

  /// Injectable HTTP client for tests.
  RecentMessagesService({
    http.Client? client,
    RecentMessagesConfig? config,
    this.strings = englishStrings,
    this.ownLogin = _noLogin,
  }) : _client = client, // ignore: prefer_initializing_formals
       _config = config ?? RecentMessagesConfig();

  final AppLocalizations Function() strings;

  /// Signed-in login, so the user's own ban lines read in the second person.
  final String? Function() ownLogin;

  static String? _noLogin() => null;

  final http.Client? _client;
  RecentMessagesConfig _config;
  final _degraded = <String>{};

  /// One notice per channel when the mirror supplies its history.
  final fallbackNotices = ChatSignal<RecentMessagesFallback>();

  /// One notice per channel when no provider is joined and stale history is
  /// served instead.
  final recoveryNotices = ChatSignal<RecentMessagesRecovery>();

  /// The source setting; a change applies from the next fetch.
  set config(RecentMessagesConfig value) {
    _config = value;
    _degraded.clear();
  }

  void dispose() {
    fallbackNotices.clear();
    recoveryNotices.clear();
    _degraded.clear();
  }

  /// Launch-warmed response bodies (consumed once). Decoding waits for the
  /// consumer so ban lines use live strings and the signed-in login.
  static final Map<String, ({Future<Uint8List> bytes, DateTime at})> _warmed =
      {};

  /// Warm bodies go stale, so entries expire after [_warmTtl] and only the
  /// newest [_maxWarmed] channels stay warmed.
  static const _warmTtl = Duration(minutes: 10);
  static const _maxWarmed = 20;

  /// Test seam for the warm-expiry clock.
  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  // Drops expired entries and the oldest ones past the cap.
  static void _pruneWarmed() {
    final cutoff = now().subtract(_warmTtl);
    _warmed.removeWhere((_, entry) => entry.at.isBefore(cutoff));
    while (_warmed.length > _maxWarmed) {
      var oldest = _warmed.entries.first;
      for (final entry in _warmed.entries) {
        if (entry.value.at.isBefore(oldest.value.at)) oldest = entry;
      }
      _warmed.remove(oldest.key);
    }
  }

  /// Warms history fetches at launch; duplicates ignored.
  static void warm(
    Iterable<String> channels, {
    int limit = 100,
    RecentMessagesConfig? config,
  }) {
    _pruneWarmed();
    final service = RecentMessagesService(config: config);
    for (final channel in channels) {
      final key = channel.toLowerCase();
      if (_warmed.containsKey(key) || FakeHistory.isFake(channel)) continue;
      // A failure before anyone awaits it must not surface as unhandled.
      _warmed[key] = (
        bytes: service._getBytes(
          '${service._config.providers.first}${_path(channel, limit)}',
        )..ignore(),
        at: now(),
      );
    }
    _pruneWarmed();
  }

  /// Returns warmed result or fresh fetch on miss/failure.
  Future<List<TwitchMessage>> fetchRecentPreferWarm(
    String channel, {
    int limit = 100,
  }) async {
    _pruneWarmed();
    final warmed = _warmed.remove(channel.toLowerCase());
    if (warmed != null) {
      try {
        final batch = await parseBody(
          await warmed.bytes,
          channel,
          strings(),
          ownLogin(),
        );
        if (batch.joined) {
          if (debugLogEnabled) {
            JankLog.note('recent $channel ${batch.messages.length} rows');
          }
          return batch.messages;
        }
      } catch (_) {
        // Refetched below.
      }
    }
    return fetchRecent(channel, limit: limit);
  }

  static String _path(String channel, int limit, {DateTime? after}) =>
      '/${Uri.encodeComponent(channel.toLowerCase())}'
      '?limit=${limit.clamp(1, 800)}'
      '${after == null ? '' : '&after=${after.millisecondsSinceEpoch}'}';

  /// The newest [limit] messages, only those received after [after] when
  /// set.
  Future<List<TwitchMessage>> fetchRecent(
    String channel, {
    int limit = 100,
    DateTime? after,
  }) => _fetchRecent(channel, limit: limit, after: after, retryUnjoined: true);

  /// A provider that is not joined to a channel joins on demand, so an
  /// unjoined answer is transient. Give it a moment before settling.
  static const _unjoinedRetryDelay = Duration(seconds: 2);

  Future<List<TwitchMessage>> _fetchRecent(
    String channel, {
    required int limit,
    required DateTime? after,
    required bool retryUnjoined,
  }) async {
    if (FakeHistory.isFake(channel)) return const [];
    final path = _path(channel, limit, after: after);
    final providers = _config.providers;
    Object? lastError;
    List<TwitchMessage>? staleFallback;
    var staleProvider = 0;
    for (var i = 0; i < providers.length; i++) {
      try {
        final result = await _fetchFrom('${providers[i]}$path', channel);
        if (result.joined) {
          if (i == 0) {
            _degraded.remove(channel);
          } else if (result.messages.isNotEmpty) {
            _noteFallback(channel, providers[i]);
          }
          return result.messages;
        }
        // Not joined: the bot serves stale history, so a mirror that is
        // joined may have the correct messages. Keep the freshest stale
        // batch in case no provider is joined.
        logDebug(
          '[RecentMessages] provider ${i + 1} (${providers[i]}) '
          'not joined (stale) - trying next',
        );
        if (staleFallback == null ||
            _isFresher(result.messages, staleFallback)) {
          staleFallback = result.messages;
          staleProvider = i;
        }
      } on RecentMessagesException catch (e) {
        // Definitive: same API across providers, no failover.
        if (e.definitive) {
          logDebug(
            '[RecentMessages] $channel: ${e.message} '
            '(definitive - no failover)',
          );
          rethrow;
        }
        logDebug(
          '[RecentMessages] provider ${i + 1} (${providers[i]}) '
          'failed ($e) - trying next',
        );
        lastError = e;
      } catch (e) {
        logDebug(
          '[RecentMessages] provider ${i + 1} (${providers[i]}) '
          'failed ($e) - trying next',
        );
        lastError = e;
      }
    }
    // No joined provider: serve the freshest stale batch if there is one.
    if (staleFallback != null) {
      if (staleFallback.isNotEmpty) {
        _noteRecovery(channel, providers[staleProvider]);
        return staleFallback;
      }
      if (!retryUnjoined) return staleFallback;
      await Future<void>.delayed(_unjoinedRetryDelay);
      try {
        return await _fetchRecent(
          channel,
          limit: limit,
          after: after,
          retryUnjoined: false,
        );
      } catch (e) {
        logDebug('[RecentMessages] $channel: unjoined retry failed ($e)');
        return staleFallback;
      }
    }
    // All providers exhausted: surface last error or wrap.
    if (lastError is RecentMessagesException) throw lastError;
    throw RecentMessagesException(strings().historyLoadFailed);
  }

  void _noteFallback(String channel, String url) {
    if (!_degraded.add(channel)) return;
    fallbackNotices.emit((channel: channel, provider: _providerName(url)));
  }

  void _noteRecovery(String channel, String url) {
    if (!_degraded.add(channel)) return;
    recoveryNotices.emit((channel: channel, provider: _providerName(url)));
  }

  String _providerName(String url) {
    if (url == _baseUrl) return 'Robotty';
    if (url == _mirrorBaseUrl) return 'Zneix';
    final host = Uri.tryParse(url)?.host;
    return host == null || host.isEmpty ? 'Custom' : host;
  }

  /// True when [candidate] is newer than [current]. Non-empty beats empty,
  /// otherwise the latest timestamp wins and an equally fresh longer batch
  /// keeps more history. Both lists are timestamp-sorted.
  static bool _isFresher(
    List<TwitchMessage> candidate,
    List<TwitchMessage> current,
  ) {
    if (current.isEmpty) return candidate.isNotEmpty;
    if (candidate.isEmpty) return false;
    final byTime = candidate.last.timestamp.compareTo(current.last.timestamp);
    if (byTime != 0) return byTime > 0;
    if (candidate.length != current.length) {
      return candidate.length > current.length;
    }
    return candidate.first.timestamp.isBefore(current.first.timestamp);
  }

  Future<({List<TwitchMessage> messages, bool joined})> _fetchFrom(
    String url,
    String channel,
  ) async {
    final batch = await parseBody(
      await _getBytes(url),
      channel,
      strings(),
      ownLogin(),
    );
    final note = batch.note;
    if (note != null) logDebug('[RecentMessages] $channel: $note');
    if (debugLogEnabled) {
      JankLog.note('recent $channel ${batch.messages.length} rows');
    }
    return (messages: batch.messages, joined: batch.joined);
  }

  /// The 200 response body of [url]; other statuses throw.
  Future<Uint8List> _getBytes(String url) async {
    final uri = Uri.parse(url);
    final ownClient = _client == null ? http.Client() : null;
    final client = _client ?? ownClient!;
    try {
      final res = await client.get(uri).timeout(httpTimeout);

      if (res.statusCode != 200) {
        // Parse JSON error codes for clean messages.
        var code = '';
        try {
          final decoded = jsonDecode(res.body);
          if (decoded is Map<String, dynamic>) {
            code = decoded['error_code'] as String? ?? '';
          }
        } catch (_) {
          // Non-JSON: generic message.
        }
        final message = switch (code) {
          'invalid_channel_login' => strings().historyInvalidChannel,
          'channel_ignored' => strings().historyChannelExcluded,
          _ => strings().historyLoadFailed,
        };
        throw RecentMessagesException(
          message,
          // Only the service's per-channel codes rule out the mirror. A bare
          // 400 or 403 can be a proxy or a region block, where the mirror
          // still answers.
          definitive:
              code == 'invalid_channel_login' || code == 'channel_ignored',
        );
      }

      DataUsageStats.I.recordHistory(res.bodyBytes.length);
      return res.bodyBytes;
    } finally {
      ownClient?.close();
    }
  }

  /// Message-line count at which a batch decodes in its own isolate: below
  /// it one spawn costs more than the decode, above it the decode would hold
  /// up a frame. A default history page sits just above.
  static const isolateLineThreshold = 50;

  /// Parses a 200 response body. Batches of [threshold] lines or more run in
  /// one isolate; the arguments are plain values so the closure captures no
  /// service state.
  @visibleForTesting
  static Future<HistoryBatch> parseBody(
    Uint8List bytes,
    String channel,
    AppLocalizations l,
    String? ownLogin, {
    int threshold = isolateLineThreshold,
  }) {
    if (!_reachesLines(bytes, threshold)) {
      return Future.value(decodeBody(bytes, channel, l, ownLogin));
    }
    return Isolate.run(() => decodeBody(bytes, channel, l, ownLogin));
  }

  /// Whether [bytes] holds at least [n] message lines, counting array elements
  /// by their `","` separators, which occur unescaped only between JSON
  /// strings. Stops at [n], so a long page scans only its head.
  static bool _reachesLines(Uint8List bytes, int n) {
    var lines = 1;
    for (var i = 0; i + 2 < bytes.length && lines < n; i++) {
      if (bytes[i] == 0x22 && bytes[i + 1] == 0x2C && bytes[i + 2] == 0x22) {
        lines++;
      }
    }
    return lines >= n;
  }

  /// Decodes, parses, sweeps and sorts one history response.
  @visibleForTesting
  static HistoryBatch decodeBody(
    Uint8List bytes,
    String channel,
    AppLocalizations l,
    String? ownLogin,
  ) {
    final body = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    // Any informational error code means this provider is not fully serving
    // the channel, so a partial batch is stale and the mirror is worth
    // asking. A clean 200 has no code at all.
    final joined = body['error_code'] == null;
    final note = body['error_code'] is String
        ? '${body['error']} (${body['error_code']})'
        : null;
    final rawMessages = body['messages'];
    if (rawMessages == null) {
      if (joined) {
        throw const FormatException('Recent-messages response has no messages');
      }
      return (messages: <TwitchMessage>[], joined: joined, note: note);
    }
    if (rawMessages is! List) {
      throw const FormatException('Recent-messages messages must be a list');
    }
    if (rawMessages.isEmpty) {
      return (messages: <TwitchMessage>[], joined: joined, note: note);
    }

    final messages = <TwitchMessage>[];
    final clearMsgTargets = <String>{};
    for (final raw in rawMessages) {
      if (raw is! String) continue;
      final msg = parseIrcMessage(raw);
      if (msg == null) continue;
      // CLEARMSG: mark target deleted (applied after batch).
      if (msg.command == 'CLEARMSG') {
        final target = msg.tags['target-msg-id'];
        if (target != null && target.isNotEmpty) {
          clearMsgTargets.add(target);
        }
        continue;
      }
      // Announcement/sub notices render as child + label.
      final child = parseAnnouncementChildFromMsg(msg, channel: channel);
      if (child != null) messages.add(child);
      final subChild = parseSubChildFromMsg(msg, channel: channel);
      if (subChild != null) messages.add(subChild);
      final parsed = parseIrcLineFromMsg(
        msg,
        channel: channel,
        l: l,
        ownLogin: ownLogin,
      );
      if (parsed != null) messages.add(parsed);
    }

    // Ban sweep: only ban/timeout targets, not announcements.
    applyBanSweep(messages);
    applyMessageDeletions(messages, clearMsgTargets);

    messages.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return (messages: messages, joined: joined, note: note);
  }

  /// Extracts deleted message id from CLEARMSG line.
  @visibleForTesting
  static String? clearMsgTargetId(String raw) {
    final msg = parseIrcMessage(raw);
    return clearMsgTargetIdFromMsg(msg);
  }

  /// Extracts deleted id from pre-parsed CLEARMSG.
  static String? clearMsgTargetIdFromMsg(IrcMessage? msg) {
    if (msg == null || msg.command != 'CLEARMSG') return null;
    final target = msg.tags['target-msg-id'];
    return (target == null || target.isEmpty) ? null : target;
  }

  /// Marks CLEARMSG deletions (survive restart).
  @visibleForTesting
  static void applyMessageDeletions(
    List<TwitchMessage> messages,
    Iterable<String> targetIds,
  ) {
    final targets = targetIds.toSet();
    if (targets.isEmpty) return;
    for (final msg in messages) {
      if (!msg.isSystem &&
          msg.messageId != null &&
          targets.contains(msg.messageId)) {
        msg.deleted = true;
      }
    }
  }

  /// Ban sweep: deletes prior messages from banned user.
  @visibleForTesting
  static void applyBanSweep(List<TwitchMessage> messages) {
    final latestBan = <String, DateTime>{};
    for (final msg in messages) {
      if (!msg.isBanNotice || msg.login.isEmpty) continue;
      final seen = latestBan[msg.login];
      if (seen == null || msg.timestamp.isAfter(seen)) {
        latestBan[msg.login] = msg.timestamp;
      }
    }
    if (latestBan.isEmpty) return;
    for (final other in messages) {
      if (other.isSystem) continue;
      final ban = latestBan[other.login];
      if (ban != null && !ban.isBefore(other.timestamp)) {
        other.deleted = true;
        other.deletedAt = ban;
      }
    }
  }

  static TwitchMessage? parseIrcLine(
    String raw, {
    String? channel,
    AppLocalizations? l,
    String? ownLogin,
  }) {
    final msg = parseIrcMessage(raw);
    return parseIrcLineFromMsg(msg, channel: channel, l: l, ownLogin: ownLogin);
  }

  static TwitchMessage? parseIrcLineFromMsg(
    IrcMessage? msg, {
    String? channel,
    AppLocalizations? l,
    String? ownLogin,
  }) {
    if (msg == null) return null;
    l ??= englishStrings();
    switch (msg.command) {
      case 'PRIVMSG':
        return _parsePrivmsg(msg, channel);
      case 'CLEARCHAT':
        return _parseClearChat(msg, channel, l, ownLogin);
      case 'USERNOTICE':
        return _parseUserNotice(msg, channel, l);
      case 'NOTICE':
        return _parseNotice(msg, channel);
      default:
        return null;
    }
  }

  /// The history server's `rm-received-ts` (milliseconds, unset on live lines)
  /// as a [DateTime], or null when the tag is absent. A junk value reads as
  /// the epoch, as it always has.
  static DateTime? _receivedAt(IrcMessage msg) {
    final tsMs = msg.tags['rm-received-ts'];
    if (tsMs == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(int.tryParse(tsMs) ?? 0);
  }

  /// A CLEARCHAT/USERNOTICE line's text: the trailing param, else the second
  /// param because Robotty strips the trailing colon.
  static String? _trailingOrParam(IrcMessage msg) =>
      msg.trailing ?? (msg.params.length > 1 ? msg.params[1] : null);

  static TwitchMessage? _parseNotice(IrcMessage msg, String? channel) {
    final text = msg.trailing;
    if (text == null || text.isEmpty) return null;

    return TwitchMessage(
      login: '',
      text: text,
      isSystem: true,
      channel: channel,
      timestamp: _receivedAt(msg) ?? DateTime.now(),
      isHistory: true,
    );
  }

  static TwitchMessage? _parsePrivmsg(IrcMessage msg, String? channel) {
    final parsed = parseIrcChatMessage(
      msg,
      channel: channel,
      timestamp: _receivedAt(msg),
      isHistory: true,
    );

    // Junk: no display name and no text.
    final rawDisplayName = msg.tags['display-name'] ?? '';
    if (rawDisplayName.isEmpty && parsed.text.isEmpty) return null;
    return parsed;
  }

  static TwitchMessage? _parseClearChat(
    IrcMessage msg,
    String? channel,
    AppLocalizations l,
    String? ownLogin,
  ) {
    // Robotty strips trailing colon.
    final targetUser = _trailingOrParam(msg);
    if (targetUser == null || targetUser.isEmpty) return null;

    final banDuration = msg.tags['ban-duration'];
    final isTimeout = banDuration != null;
    final durationSec = isTimeout ? int.tryParse(banDuration) : null;

    final ts = _receivedAt(msg) ?? DateTime.now();

    return TwitchMessage(
      login: targetUser,
      text: l.banLine(
        banNoticeText(
          l,
          user: targetUser,
          isTimeout: isTimeout,
          durationSec: durationSec,
          self: targetUser.toLowerCase() == ownLogin?.toLowerCase(),
        ),
      ),
      isSystem: true,
      isBanNotice: true,
      channel: channel,
      timestamp: ts,
      isHistory: true,
    );
  }

  static TwitchMessage? _parseUserNotice(
    IrcMessage msg,
    String? channel,
    AppLocalizations l,
  ) {
    var msgId = msg.tags['msg-id'] ?? '';
    if (msgId.isEmpty) return null;
    // Drop mirrored shared-chat notices except announcements.
    if (msgId == 'sharedchatnotice') {
      final sourceMsgId = msg.tags['source-msg-id'];
      if (sourceMsgId != 'announcement') return null;
      msgId = 'announcement';
    }
    // Only announcements carry login; empty prevents false ban sweep.
    final isAnnouncement = msgId == 'announcement';
    final login = isAnnouncement ? (msg.tags['login'] ?? '') : '';
    final displayName = msg.tags['display-name'] ?? login;
    final systemMsg =
        msg.tags['system-msg'] != null && msg.tags['system-msg']!.isNotEmpty
        ? msg.tags['system-msg']
        : null;

    final ts = _receivedAt(msg) ?? DateTime.now();
    // Robotty strips trailing colon.
    final text = _trailingOrParam(msg);
    final isSubWithText =
        (msgId == 'sub' || msgId == 'resub' || msgId == 'modiversary') &&
        (text?.trim().isNotEmpty ?? false);

    return TwitchMessage(
      login: login,
      text: buildUserNoticeText(
        msgId: msgId,
        displayName: displayName,
        announcementLabel: l.announcementLabel,
        systemMsg: systemMsg,
      ),
      isSystem: true,
      // Namespaced id avoids collision with child message.
      messageId: userNoticeLabelId(msg.tags['id']),
      // Announcements use banner accent; others default purple.
      systemAccent: isAnnouncement
          ? userNoticeAccent(
              'announcement',
              announcementColorParam: msg.tags['msg-param-color'],
            )
          : userNoticeAccent(msgId),
      channel: channel,
      // +1ms so child sorts above label.
      timestamp: isAnnouncement || isSubWithText
          ? ts.add(const Duration(milliseconds: 1))
          : ts,
      isHistory: true,
    );
  }

  /// Child message for sub/resub/modiversary with text, or null.
  @visibleForTesting
  static TwitchMessage? parseSubChild(String raw, {String? channel}) {
    final msg = parseIrcMessage(raw);
    return parseSubChildFromMsg(msg, channel: channel);
  }

  static TwitchMessage? parseSubChildFromMsg(
    IrcMessage? msg, {
    String? channel,
  }) {
    if (msg == null || msg.command != 'USERNOTICE') return null;
    final msgId = msg.tags['msg-id'];
    if (msgId != 'sub' && msgId != 'resub' && msgId != 'modiversary') {
      return null;
    }
    // Robotty strips trailing colon.
    final text = _trailingOrParam(msg)?.trim();
    if (text == null || text.isEmpty) return null;

    final login = (msg.tags['login'] ?? '').toLowerCase();
    final displayName = msg.tags['display-name'] ?? login;

    final ts = _receivedAt(msg) ?? DateTime.now();

    return TwitchMessage(
      login: login,
      displayName: displayName,
      text: text,
      color: msg.tags['color'],
      userId: msg.tags['user-id'],
      messageId: msg.tags['id'],
      badges: parseIrcBadges(
        msg.tags['badges'],
        infoTag: msg.tags['badge-info'],
      ),
      emotePositions: parseIrcEmotePositions(
        msg.tags['emotes'],
        originalText: text,
        strippedText: text,
      ),
      systemAccent: announcementColors['PRIMARY'],
      channel: channel,
      timestamp: ts,
      isHistory: true,
    );
  }

  /// Child message for announcement USERNOTICE, or null.
  @visibleForTesting
  static TwitchMessage? parseAnnouncementChild(String raw, {String? channel}) {
    final msg = parseIrcMessage(raw);
    return parseAnnouncementChildFromMsg(msg, channel: channel);
  }

  static TwitchMessage? parseAnnouncementChildFromMsg(
    IrcMessage? msg, {
    String? channel,
  }) {
    if (msg == null || msg.command != 'USERNOTICE') return null;
    // Mirrored shared-chat announcements: real type in source-msg-id.
    final rawMsgId = msg.tags['msg-id'];
    if (rawMsgId != 'announcement' &&
        !(rawMsgId == 'sharedchatnotice' &&
            msg.tags['source-msg-id'] == 'announcement')) {
      return null;
    }
    // Robotty strips trailing colon.
    final text = _trailingOrParam(msg)?.trim();
    if (text == null || text.isEmpty) return null;

    final login = (msg.tags['login'] ?? '').toLowerCase();
    final displayName = msg.tags['display-name'] ?? login;

    final ts = _receivedAt(msg) ?? DateTime.now();

    return TwitchMessage(
      login: login,
      displayName: displayName,
      text: text,
      color: msg.tags['color'],
      userId: msg.tags['user-id'],
      messageId: msg.tags['id'],
      badges: parseIrcBadges(
        msg.tags['badges'],
        infoTag: msg.tags['badge-info'],
      ),
      emotePositions: parseIrcEmotePositions(
        msg.tags['emotes'],
        originalText: text,
        strippedText: text,
      ),
      systemAccent:
          announcementColorFor(msg.tags['msg-param-color']) ??
          announcementColors['PRIMARY'],
      channel: channel,
      timestamp: ts,
      isHistory: true,
    );
  }
}
