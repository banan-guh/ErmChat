import 'dart:convert';
import 'dart:isolate';
import '../../emotes/emote.dart';
import '../../util/log.dart';
import 'emote_http.dart';

class SevenTvChannelResponse {
  final List<Emote> emotes;
  final String? userId;
  final String? emoteSetId;

  /// Index of the Twitch connection in the user's connection list. -1 when
  /// the payload has none, so a socket update cannot be attributed safely.
  final int connectionIndex;

  SevenTvChannelResponse({required this.emotes, this.userId, this.emoteSetId, this.connectionIndex = -1});
}

class SevenTvEmoteProvider {
  static const int _zeroWidthFlag = 1 << 8;

  /// Only this set kind is usable anywhere; channel and seasonal sets stay
  /// channel-scoped. Observed values: personal 4, channel 0.
  static const int _personalSetFlag = 1 << 2;

  /// Whether a set payload (`user.emote_sets[]` entry or `emote-sets/<id>`
  /// response) is a personal set. Missing flags fail closed.
  static bool isPersonalSet(Map<String, dynamic> data) {
    final flags = data['flags'];
    return flags is int && (flags & _personalSetFlag) != 0;
  }

  static Future<List<Emote>> fetchGlobal() async {
    final uri = Uri.parse('https://7tv.io/v3/emote-sets/global');
    final res = await getEmoteList(uri);
    if (res.statusCode != 200) return [];
    // ~2MB global set: decode off main isolate.
    return Isolate.run(() {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final items = data['emotes'] as List<dynamic>? ?? [];
      return _parseEmotes(items, global: true);
    });
  }

  static Future<SevenTvChannelResponse> fetchChannelResponse(String channelId) async {
    final uri = Uri.parse('https://7tv.io/v3/users/twitch/$channelId');
    final res = await getEmoteList(uri);
    if (res.statusCode != 200) return SevenTvChannelResponse(emotes: []);
    return Isolate.run(() {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final user = data['user'] as Map<String, dynamic>?;
      final userId = user?['id'] as String?;
      final emoteSet = data['emote_set'] as Map<String, dynamic>?;
      final emoteSetId = emoteSet?['id'] as String?;
      final items = emoteSet?['emotes'] as List<dynamic>? ?? [];
      return SevenTvChannelResponse(
        emotes: _parseEmotes(items, channel: true),
        userId: userId,
        emoteSetId: emoteSetId,
        connectionIndex: _twitchConnectionIndex(user),
      );
    });
  }

  /// Index of the Twitch connection, or -1 when the user has none. The index
  /// is what `user.update` reports for a set switch.
  static int _twitchConnectionIndex(Map<String, dynamic>? user) {
    final connections = user?['connections'] as List<dynamic>? ?? const [];
    for (var i = 0; i < connections.length; i++) {
      final connection = connections[i];
      if (connection is Map<String, dynamic> && connection['platform'] == 'TWITCH') {
        return i;
      }
    }
    return -1;
  }

  /// Personal set ids for a Twitch user id (`user.emote_sets`). Channel and
  /// seasonal sets are excluded; contents need a per-set [fetchEmoteSet].
  /// The endpoint hides sets the account may no longer use, so it reports a
  /// lapsed subscription. Non-200 responses throw so callers drop sets only
  /// on a real answer.
  static Future<List<String>> fetchOwnedSetIds(String twitchId) async {
    final uri = Uri.parse('https://7tv.io/v3/users/twitch/$twitchId');
    final res = await getEmoteList(uri);
    if (res.statusCode != 200) {
      throw StateError('7TV user $twitchId: HTTP ${res.statusCode}');
    }
    return Isolate.run(() {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return parseOwnedSetIds(data);
    });
  }

  static List<String> parseOwnedSetIds(Map<String, dynamic> data) {
    final user = data['user'] as Map<String, dynamic>?;
    final sets = user?['emote_sets'] as List<dynamic>? ?? [];
    return [
      for (final entry in sets)
        if (entry is Map<String, dynamic> && entry['id'] is String && isPersonalSet(entry)) entry['id'] as String,
    ];
  }

  /// Whether 7TV still has [emoteId]: true on 200, false on 404, null when
  /// the answer is unknown (network, rate limit, server error). A removed
  /// set entry does not mean the emote is gone, so this asks the emote
  /// itself.
  static Future<bool?> exists(String emoteId) async {
    try {
      final res = await getEmoteList(Uri.parse('https://7tv.io/v3/emotes/$emoteId'));
      if (res.statusCode == 200) return true;
      if (res.statusCode == 404) return false;
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Emotes of one personal set by id. Non-personal sets return empty so a
  /// mistargeted id never leaks channel emotes into the global merge.
  /// Non-200 responses throw so callers keep what they already have.
  static Future<List<Emote>> fetchEmoteSet(String setId) async {
    final uri = Uri.parse('https://7tv.io/v3/emote-sets/$setId');
    final res = await getEmoteList(uri);
    if (res.statusCode != 200) {
      throw StateError('7TV emote set $setId: HTTP ${res.statusCode}');
    }
    return Isolate.run(() {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      if (!isPersonalSet(data)) return <Emote>[];
      final items = data['emotes'] as List<dynamic>? ?? [];
      return _parseEmotes(items, personal: true);
    });
  }

  static Emote? parseSingleEmote(Map<String, dynamic> item, {bool channel = false, bool personal = false}) {
    final emotes = _parseEmotes([item], channel: channel, personal: personal);
    return emotes.isNotEmpty ? emotes.first : null;
  }

  static List<Emote> _parseEmotes(
    List<dynamic> items, {
    bool global = false,
    bool channel = false,
    bool personal = false,
  }) {
    final emotes = <Emote>[];
    for (final entry in items) {
      Map<String, dynamic> item;
      if (entry is! Map<String, dynamic>) continue;
      final nested = entry['emote'];
      if (nested == null) {
        item = entry;
      } else if (nested is Map<String, dynamic>) {
        item = nested;
      } else {
        continue;
      }

      final id = item['id'] as String?;
      final name = item['name'] as String?;
      if (id == null || name == null) continue;

      final data = item['data'] as Map<String, dynamic>? ?? item;

      final host = data['host'] as Map<String, dynamic>?;
      if (host == null) continue;
      final baseUrl = host['files'] as List<dynamic>?;
      if (baseUrl == null || baseUrl.isEmpty) continue;

      String? smallUrl;
      String? mediumUrl;
      String? largeUrl;
      bool isAnimated = false;
      double relativeScale = 1.0;
      double aspectRatio = 1.0;
      for (final fileEntry in baseUrl) {
        if (fileEntry is! Map<String, dynamic>) continue;
        final file = fileEntry;
        final format = file['format'] as String?;
        final name = file['name'] as String?;
        if (name == null || format != 'WEBP') continue;
        final hostUrl = host['url'] as String? ?? '';
        final fullUrl = 'https:$hostUrl/$name';
        final multiplierStr = name.split('x').first;
        final multiplier = int.tryParse(multiplierStr);
        if (multiplierStr == '1') {
          smallUrl ??= fullUrl;
        } else if (multiplierStr == '2') {
          mediumUrl ??= fullUrl;
        } else if (multiplierStr == '3') {
          // 3x backs large only until a 4x file replaces it.
          largeUrl ??= fullUrl;
        } else if (multiplierStr == '4') {
          largeUrl = fullUrl;
        }
        // Static emotes are WEBP too; only the payload flag marks animation.
        isAnimated = data['animated'] == true;
        final fileWidth = file['width'] as int?;
        final fileHeight = file['height'] as int?;
        if (fileHeight != null) {
          if (multiplier != null && multiplier > 0) {
            relativeScale = fileHeight / (multiplier * 32.0);
          }
        }
        if (fileWidth != null && fileHeight != null && fileHeight > 0) {
          aspectRatio = fileWidth / fileHeight;
        }
      }
      if (smallUrl == null && mediumUrl == null && largeUrl == null) continue;

      bool isZeroWidth = false;
      final flags = data['flags'];
      if (flags is int) {
        isZeroWidth = (flags & _zeroWidthFlag) != 0;
      } else if (flags != null) {
        logDebug('7TV: unexpected flags type: ${flags.runtimeType} (value: $flags)');
      }

      // Alias name recorded when it differs from display name.
      final baseName = data['name'] as String?;
      final owner = data['owner'] as Map<String, dynamic>?;
      final ownerName = owner?['display_name'] as String?;

      // Unlisted flag parsed; EmoteManager owns visibility (no refetch needed).
      final listed = data['listed'];
      // Personal sets only allow emotes whose version state is approved.
      // Missing state (older payloads) stays usable.
      final state = data['state'];
      final personalUse = state is List ? state.contains('PERSONAL') : true;

      final timestamp = item['timestamp'];

      // One stored URL, the rest derive from its scale token. A set without
      // a 4x file keeps its 3x large, since the derived 4x would not exist.
      final urls = Emote.compactUrls(EmoteType.sevenTv, smallUrl, mediumUrl, largeUrl);
      emotes.add(
        Emote(
          id: id,
          code: name,
          meta: SevenTvMeta(
            creator: EmoteStringIntern.internOrNull(ownerName),
            baseName: baseName != null && baseName != name ? baseName : null,
            unlisted: listed is bool && !listed,
            personalUse: personalUse,
            relativeScale: relativeScale,
            aspectRatio: aspectRatio,
          ),
          smallUrl: urls.$1,
          mediumUrl: urls.$2,
          largeUrl: urls.$3,
          isAnimated: isAnimated,
          createdAtMs: timestamp is num ? timestamp.toInt() : null,
          scope: personal
              ? EmoteScope.personal
              : global
              ? EmoteScope.global
              : channel
              ? EmoteScope.channel
              : EmoteScope.global,
          isZeroWidth: isZeroWidth,
        ),
      );
    }
    return emotes;
  }
}
