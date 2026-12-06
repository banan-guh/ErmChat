import 'dart:convert';
import 'package:http/http.dart' as http;
import '../twitch_config.dart';
import '../models/twitch_badge.dart';
import '../util/constants.dart';
import '../util/log.dart';
import '../util/signal.dart';
import 'twitch_auth.dart';

class TwitchBadgeService {
  TwitchBadgeService({http.Client? client, DateTime Function()? now})
    : _client = client ?? http.Client(),
      _now = now ?? DateTime.now;

  final http.Client _client;
  final DateTime Function() _now;

  /// Closes the underlying HTTP client; the provider calls this on teardown.
  void close() {
    _client.close();
    fetched.clear();
  }

  /// Each badge list a fetch returned (channel null for global), for the
  /// archive's set history.
  final fetched = ChatSignal<({String? channel, Map<String, BadgeSet> sets})>();

  final _globalBadges = <String, BadgeSet>{};
  final _channelBadges = <String, Map<String, BadgeSet>>{};
  // Channels whose badges were fetched successfully; a resubscribe reuses
  // the cache instead of re-downloading the same channel badges.
  final _channelBadgesFetched = <String>{};
  final _channelAvatars = <String, String>{};
  // broadcasterId -> login / display name (shared-chat source channels).
  final _channelLogins = <String, String>{};
  final _channelDisplayNames = <String, String>{};
  // A settled users read with no avatar still has a login, so later messages
  // must not re-issue the same Helix request. A failed read gets a retry
  // window instead of one request per mirrored chat message.
  final _avatarSettled = <String>{};
  final _avatarRetryAt = <String, DateTime>{};
  static const _avatarRetryBackoff = Duration(minutes: 1);

  int _version = 0;

  /// Bumps on avatar/login/displayName changes for cache invalidation.
  int get version => _version;

  bool _globalFetched = false;
  // In-flight dedup: concurrent fetches for the same resource are coalesced.
  Future<void>? _inflightGlobal;
  final _inflightChannelBadges = <String, Future<void>>{};
  final _inflightAvatars = <String, Future<void>>{};

  Future<void> fetchGlobalBadges(TwitchAuth auth) async {
    if (_globalFetched) return;
    _inflightGlobal ??= () async {
      final sets = await _fetchBadgeSets(
        Uri.parse('https://api.twitch.tv/helix/chat/badges/global'),
        auth,
      );
      if (sets.isEmpty) {
        // Don't latch failures; retry on next call.
        return;
      }
      _globalBadges.addAll(sets);
      _globalFetched = true;
      fetched.emit((channel: null, sets: sets));
      // Span caches keyed on the version drop their badge-less rows.
      _version++;
    }();
    try {
      await _inflightGlobal!;
    } finally {
      _inflightGlobal = null;
    }
  }

  Future<void> fetchChannelBadges(
    TwitchAuth auth,
    String broadcasterId,
    String channel,
  ) async {
    if (_channelBadgesFetched.contains(channel)) return;
    final existing = _inflightChannelBadges[channel];
    if (existing != null) return existing;
    final future = _doFetchChannelBadges(auth, broadcasterId, channel);
    _inflightChannelBadges[channel] = future;
    try {
      await future;
    } finally {
      _inflightChannelBadges.remove(channel);
    }
  }

  Future<void> _doFetchChannelBadges(
    TwitchAuth auth,
    String broadcasterId,
    String channel,
  ) async {
    final sets = await _fetchBadgeSets(
      Uri.parse(
        'https://api.twitch.tv/helix/chat/badges?broadcaster_id=$broadcasterId',
      ),
      auth,
    );
    if (sets.isNotEmpty) {
      _channelBadges[channel] = sets;
      _channelBadgesFetched.add(channel);
      fetched.emit((channel: channel, sets: sets));
      _version++;
    }
  }

  /// Channel badges override global ones with the same set id.
  BadgeVersion? resolveBadge(String channel, String setId, String versionId) =>
      _channelBadges[channel]?[setId]?.versions[versionId] ??
      _globalBadges[setId]?.versions[versionId];

  void clearChannel(String channel) {
    _channelBadges.remove(channel);
    _channelBadgesFetched.remove(channel);
  }

  String? resolveChannelAvatar(String broadcasterId) {
    return _channelAvatars[broadcasterId];
  }

  /// Resolved IRC login for [broadcasterId]; keys shared-chat source channels.
  String? resolveChannelLogin(String broadcasterId) {
    return _channelLogins[broadcasterId];
  }

  /// Display name for [broadcasterId].
  String? resolveChannelDisplayName(String broadcasterId) {
    return _channelDisplayNames[broadcasterId];
  }

  Future<void> fetchChannelAvatar(TwitchAuth auth, String broadcasterId) async {
    if (_channelAvatars.containsKey(broadcasterId) ||
        _avatarSettled.contains(broadcasterId)) {
      return;
    }
    final retryAt = _avatarRetryAt[broadcasterId];
    if (retryAt != null) {
      if (_now().isBefore(retryAt)) return;
      _avatarRetryAt.remove(broadcasterId);
    }
    final existing = _inflightAvatars[broadcasterId];
    if (existing != null) return existing;
    final future = _doFetchChannelAvatar(auth, broadcasterId);
    _inflightAvatars[broadcasterId] = future;
    try {
      await future;
    } finally {
      _inflightAvatars.remove(broadcasterId);
    }
  }

  Future<void> _doFetchChannelAvatar(
    TwitchAuth auth,
    String broadcasterId,
  ) async {
    try {
      final uri = Uri.parse(
        'https://api.twitch.tv/helix/users?id=$broadcasterId',
      );
      final headers = _headers(auth);
      final res = await _client.get(uri, headers: headers).timeout(httpTimeout);
      if (res.statusCode != 200) {
        _avatarRetryAt[broadcasterId] = _now().add(_avatarRetryBackoff);
        return;
      }
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final list = data['data'] as List<dynamic>?;
      if (list == null || list.isEmpty) {
        _avatarRetryAt[broadcasterId] = _now().add(_avatarRetryBackoff);
        return;
      }
      final user = list[0] as Map<String, dynamic>;
      final avatarUrl = user['profile_image_url'] as String?;
      final login = user['login'] as String?;
      final displayName = user['display_name'] as String?;
      if (avatarUrl != null) _channelAvatars[broadcasterId] = avatarUrl;
      if (login != null && login.isNotEmpty) {
        _channelLogins[broadcasterId] = login.toLowerCase();
      }
      if (displayName != null && displayName.isNotEmpty) {
        _channelDisplayNames[broadcasterId] = displayName;
      }
      _avatarSettled.add(broadcasterId);
      _version++;
    } catch (e) {
      logDebug('Channel avatar fetch error: $e');
      _avatarRetryAt[broadcasterId] = _now().add(_avatarRetryBackoff);
    }
  }

  /// Runtime cache reset (account switch), not teardown.
  void resetCaches() {
    _globalBadges.clear();
    _channelBadges.clear();
    _channelBadgesFetched.clear();
    _channelAvatars.clear();
    _channelLogins.clear();
    _channelDisplayNames.clear();
    _avatarSettled.clear();
    _avatarRetryAt.clear();
    _globalFetched = false;
  }

  /// Helix headers without a token: skips Authorization instead of sending
  /// a bare `Bearer `, which Twitch rejects as malformed.
  static Map<String, String> _headers(TwitchAuth auth) {
    final token = auth.accessToken;
    return {
      'Client-ID': TwitchConfig.clientId,
      if (token != null) 'Authorization': 'Bearer $token',
    };
  }

  Future<Map<String, BadgeSet>> _fetchBadgeSets(
    Uri uri,
    TwitchAuth auth,
  ) async {
    try {
      final headers = _headers(auth);
      final res = await _client.get(uri, headers: headers).timeout(httpTimeout);
      if (res.statusCode != 200) {
        logDebug('Badge fetch failed (${res.statusCode}): ${res.body}');
        return {};
      }
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final list = data['data'] as List<dynamic>? ?? [];
      final sets = <String, BadgeSet>{};
      for (final item in list) {
        final itemMap = item as Map<String, dynamic>;
        final setId = itemMap['set_id'] as String?;
        final versionsList = itemMap['versions'] as List<dynamic>?;
        if (setId == null || versionsList == null) continue;
        final versions = <String, BadgeVersion>{};
        for (final v in versionsList) {
          final vMap = v as Map<String, dynamic>;
          final id = vMap['id'] as String?;
          final imageUrl =
              (vMap['image_url_4x'] ??
                      vMap['image_url_2x'] ??
                      vMap['image_url_1x'])
                  as String?;
          if (id == null || imageUrl == null) continue;
          versions[id] = BadgeVersion(
            imageUrl: imageUrl,
            title: vMap['title'] as String?,
          );
        }
        if (versions.isNotEmpty) {
          sets[setId] = BadgeSet(versions: versions);
        }
      }
      return sets;
    } catch (e) {
      logDebug('Badge fetch error: $e');
      return {};
    }
  }
}
