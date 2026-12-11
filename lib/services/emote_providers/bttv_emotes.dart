import 'dart:convert';
import 'dart:isolate';
import 'package:flutter/foundation.dart' show visibleForTesting;
import '../../emotes/emote.dart';
import '../../util/log.dart';
import 'emote_http.dart';

class BttvEmoteProvider {
  // BTTV overlay codes: hardcoded (API doesn't mark them).
  static const _zeroWidthCodes = {
    'SoSnowy',
    'IceCold',
    'SantaHat',
    'TopHat',
    'ReinDeer',
    'CandyCane',
    'cvMask',
    'cvHazmat',
    'cvCompost',
  };

  @visibleForTesting
  static List<Emote> parseEmotes(List<dynamic> items, {bool channel = false}) => _parseEmotes(items, channel: channel);

  static Future<List<Emote>> fetchGlobal() async {
    final uri = Uri.parse('https://api.betterttv.net/3/cached/emotes/global');
    final res = await getEmoteList(uri);
    if (res.statusCode != 200) return [];
    return Isolate.run(() {
      final data = jsonDecode(res.body) as List<dynamic>;
      return _parseEmotes(data);
    });
  }

  static Future<List<Emote>> fetchChannel(String channelId) async {
    final uri = Uri.parse('https://api.betterttv.net/3/cached/users/twitch/$channelId');
    final res = await getEmoteList(uri);
    if (res.statusCode != 200) return [];
    return Isolate.run(() {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final channelEmotes = data['channelEmotes'] as List<dynamic>? ?? [];
      final sharedEmotes = data['sharedEmotes'] as List<dynamic>? ?? [];
      return [..._parseEmotes(channelEmotes, channel: true), ..._parseEmotes(sharedEmotes, channel: true)];
    });
  }

  static List<Emote> _parseEmotes(List<dynamic> items, {bool channel = false}) {
    final emotes = <Emote>[];
    for (final item in items) {
      final id = item['id'] as String?;
      final code = item['code'] as String?;
      if (id == null || code == null) continue;

      final isAnimated = item['imageType'] == 'gif';
      final width = (item['width'] as num?)?.toDouble();
      final height = (item['height'] as num?)?.toDouble();
      final hasSize = width != null && height != null && width > 0 && height > 0;

      bool isZeroWidth = false;
      final zwField = item['zeroWidth'];
      if (zwField is bool) {
        isZeroWidth = zwField;
      } else if (zwField != null) {
        logDebug('BTTV: unexpected zeroWidth field type: ${zwField.runtimeType}');
      }
      // API never sends zeroWidth; hardcoded list drives overlay rendering.
      isZeroWidth = isZeroWidth || _zeroWidthCodes.contains(code);

      // One stored URL, the rest derive from its scale token.
      final urls = Emote.compactUrls(
        EmoteType.bttv,
        'https://cdn.betterttv.net/emote/$id/1x',
        'https://cdn.betterttv.net/emote/$id/2x',
        'https://cdn.betterttv.net/emote/$id/3x',
      );
      emotes.add(
        Emote(
          id: id,
          code: code,
          meta: BttvMeta(relativeScale: hasSize ? height / 28 : 1.0, aspectRatio: hasSize ? width / height : 1.0),
          smallUrl: urls.$1,
          mediumUrl: urls.$2,
          largeUrl: urls.$3,
          isAnimated: isAnimated,
          createdAtMs: objectIdMs(id),
          scope: channel ? EmoteScope.channel : EmoteScope.global,
          isZeroWidth: isZeroWidth,
        ),
      );
    }
    return emotes;
  }
}

/// BTTV ids are Mongo ObjectIds: the first four bytes are the creation time
/// in seconds. Null for anything else.
int? objectIdMs(String id) {
  if (id.length != 24) return null;
  final seconds = int.tryParse(id.substring(0, 8), radix: 16);
  return seconds == null ? null : seconds * 1000;
}
