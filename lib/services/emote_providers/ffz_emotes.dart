import 'dart:convert';
import 'dart:isolate';
import 'package:flutter/foundation.dart' show visibleForTesting;
import '../../emotes/emote.dart';
import 'emote_http.dart';

class FfzEmoteProvider {
  @visibleForTesting
  static Emote? parseEmote(dynamic item, {String? ownerChannel}) => _parseEmote(item, ownerChannel: ownerChannel);

  static Future<List<Emote>> fetchGlobal() async {
    final uri = Uri.parse('https://api.frankerfacez.com/v1/set/global');
    final res = await getEmoteList(uri);
    if (res.statusCode != 200) return [];
    return Isolate.run(() {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final sets = data['sets'] as Map<String, dynamic>? ?? {};
      // Every global set loads for everyone, including the ones FFZ grants to
      // named supporters (`users` map): other clients send them freely.
      final emotes = <Emote>[];
      for (final setEntry in sets.entries) {
        final setMap = setEntry.value as Map<String, dynamic>;
        final items = setMap['emoticons'] as List<dynamic>? ?? [];
        for (final item in items) {
          final parsed = _parseEmote(item);
          if (parsed != null) emotes.add(parsed);
        }
      }
      return emotes;
    });
  }

  static Future<List<Emote>> fetchChannel(String channelId) async {
    final uri = Uri.parse('https://api.frankerfacez.com/v1/room/id/$channelId');
    final res = await getEmoteList(uri);
    if (res.statusCode != 200) return [];
    return Isolate.run(() {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final sets = data['sets'] as Map<String, dynamic>? ?? {};
      final emotes = <Emote>[];
      for (final setEntry in sets.values) {
        final setMap = setEntry as Map<String, dynamic>;
        final items = setMap['emoticons'] as List<dynamic>? ?? [];
        for (final item in items) {
          final owner = item['owner'] is Map ? (item['owner'] as Map)['display_name'] as String? : null;
          final parsed = _parseEmote(item, ownerChannel: owner);
          if (parsed != null) {
            emotes.add(parsed.copyWith(scope: EmoteScope.channel));
          }
        }
      }
      return emotes;
    });
  }

  static Emote? _parseEmote(dynamic item, {String? ownerChannel}) {
    final id = item['id']?.toString();
    final name = item['name'] as String?;
    if (id == null || name == null) return null;
    // `animated` is a per-scale URL map when the emote animates, null
    // otherwise (never a bool on live data). Prefer animated art when set.
    final animatedUrls = item['animated'] is Map ? Map<String, dynamic>.from(item['animated'] as Map) : null;
    final urls =
        (animatedUrls != null && animatedUrls.isNotEmpty ? animatedUrls : item['urls']) as Map<String, dynamic>?;
    final url1 = urls?['1'] as String?;
    final url2 = urls?['2'] as String?;
    final url4 = urls?['4'] as String?;
    String abs(String url) => url.startsWith('http') ? url : 'https:$url';
    final smallUrl = url1 != null ? abs(url1) : null;
    final mediumUrl = url2 != null ? abs(url2) : null;
    final largeUrl = url4 != null ? abs(url4) : null;
    if (smallUrl == null && mediumUrl == null && largeUrl == null) return null;
    final isAnimated = animatedUrls != null && animatedUrls.isNotEmpty;
    final width = (item['width'] as num?)?.toDouble();
    final height = (item['height'] as num?)?.toDouble();
    final hasSize = width != null && height != null && width > 0 && height > 0;
    // A modifier stacks on the emote before it; its flags say whether it
    // draws as an overlay or applies effects instead (offsets ignored).
    final isZeroWidth = item['modifier'] == true;
    final flags = item['modifier_flags'];
    // One stored URL, the rest derive from its scale token.
    final compacted = Emote.compactUrls(EmoteType.ffz, smallUrl, mediumUrl, largeUrl);
    return Emote(
      id: id,
      code: name,
      meta: FfzMeta(
        ownerChannel: ownerChannel,
        effects: isZeroWidth ? (flags is num ? flags.toInt() : 0) : null,
        relativeScale: hasSize ? height / 32 : 1.0,
        aspectRatio: hasSize ? width / height : 1.0,
      ),
      smallUrl: compacted.$1,
      mediumUrl: compacted.$2,
      largeUrl: compacted.$3,
      isAnimated: isAnimated,
      isZeroWidth: isZeroWidth,
      createdAtMs: DateTime.tryParse(item['created_at'] as String? ?? '')?.millisecondsSinceEpoch,
    );
  }
}
