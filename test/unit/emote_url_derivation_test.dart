import 'dart:convert';

import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/services/emote_providers/bttv_emotes.dart';
import 'package:ermchat/services/emote_providers/ffz_emotes.dart';
import 'package:ermchat/services/emote_providers/seven_tv_emotes.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _sevenTvItem({required List<String> files, String creator = 'SomeCreator'}) => {
  'id': '7tv1',
  'name': 'CoolEmote',
  'data': <String, dynamic>{
    'name': 'CoolEmote',
    'host': <String, dynamic>{
      'url': '//cdn.7tv.app/emote/7tv1',
      'files': [
        for (final name in files) {'name': name, 'format': 'WEBP', 'width': 32, 'height': 32},
      ],
    },
    'animated': false,
    'listed': true,
    'state': ['PERSONAL'],
    'owner': <String, dynamic>{'display_name': creator},
  },
  'timestamp': 123,
};

void main() {
  group('derived URLs', () {
    test('twitch rewrites only the scale token', () {
      const emote = Emote(
        id: '123',
        code: 'Kappa',
        meta: TwitchMeta(kind: TwitchEmoteKind.standard),
        mediumUrl: 'https://static-cdn.jtvnw.net/emoticons/v2/123/animated/light/2.0',
      );
      expect(emote.urlFor(EmoteScale.small), 'https://static-cdn.jtvnw.net/emoticons/v2/123/animated/light/1.0');
      expect(emote.urlFor(EmoteScale.medium), 'https://static-cdn.jtvnw.net/emoticons/v2/123/animated/light/2.0');
      expect(
        emote.urlFor(EmoteScale.large),
        'https://static-cdn.jtvnw.net/emoticons/v2/123/animated/light/3.0',
        reason: 'the card keeps the same format and theme at large',
      );
    });

    test('bttv derives 1x and 3x from the stored 2x', () {
      const emote = Emote(
        id: 'abc',
        code: 'SourPls',
        meta: BttvMeta(),
        mediumUrl: 'https://cdn.betterttv.net/emote/abc/2x',
      );
      expect(emote.urlFor(EmoteScale.small), 'https://cdn.betterttv.net/emote/abc/1x');
      expect(emote.urlFor(EmoteScale.medium), 'https://cdn.betterttv.net/emote/abc/2x');
      expect(
        emote.urlFor(EmoteScale.large),
        'https://cdn.betterttv.net/emote/abc/3x',
        reason: 'the card renders the same BTTV file at large',
      );
    });

    test('ffz derives 1 and 4 from the stored 2', () {
      const emote = Emote(
        id: '42',
        code: 'ZreknarF',
        meta: FfzMeta(),
        mediumUrl: 'https://cdn.frankerfacez.com/emote/42/2',
      );
      expect(emote.urlFor(EmoteScale.small), 'https://cdn.frankerfacez.com/emote/42/1');
      expect(emote.urlFor(EmoteScale.medium), 'https://cdn.frankerfacez.com/emote/42/2');
      expect(
        emote.urlFor(EmoteScale.large),
        'https://cdn.frankerfacez.com/emote/42/4',
        reason: 'FFZ large is the 4x file, not 3x',
      );
    });

    test('7tv derives webp sizes from the stored 2x', () {
      const emote = Emote(
        id: '7tv1',
        code: 'CoolEmote',
        meta: SevenTvMeta(),
        mediumUrl: 'https://cdn.7tv.app/emote/7tv1/2x.webp',
      );
      expect(emote.urlFor(EmoteScale.small), 'https://cdn.7tv.app/emote/7tv1/1x.webp');
      expect(emote.urlFor(EmoteScale.medium), 'https://cdn.7tv.app/emote/7tv1/2x.webp');
      expect(
        emote.urlFor(EmoteScale.large),
        'https://cdn.7tv.app/emote/7tv1/4x.webp',
        reason: '7TV large is the 4x file',
      );
    });

    test('a small anchor still serves medium and large', () {
      const emote = Emote(
        id: '42',
        code: 'ZreknarF',
        meta: FfzMeta(),
        smallUrl: 'https://cdn.frankerfacez.com/emote/42/1',
      );
      expect(emote.urlFor(EmoteScale.small), 'https://cdn.frankerfacez.com/emote/42/1');
      expect(
        emote.urlFor(EmoteScale.medium),
        'https://cdn.frankerfacez.com/emote/42/2',
        reason: 'a missing medium derives from whichever scale exists',
      );
      expect(emote.urlFor(EmoteScale.large), 'https://cdn.frankerfacez.com/emote/42/4');
    });

    test('unknown shapes keep every stored URL and derive nothing', () {
      const emote = Emote(
        id: 'x',
        code: 'X',
        meta: BttvMeta(),
        smallUrl: 'https://example.com/1x.png',
        mediumUrl: 'https://example.com/2x.png',
        largeUrl: 'https://example.com/3x.png',
      );
      expect(emote.urlFor(EmoteScale.small), 'https://example.com/1x.png');
      expect(emote.urlFor(EmoteScale.medium), 'https://example.com/2x.png');
      expect(
        emote.urlFor(EmoteScale.large),
        'https://example.com/3x.png',
        reason: 'a future CDN shape keeps working exactly as today',
      );
      const single = Emote(id: 'y', code: 'Y', meta: BttvMeta(), mediumUrl: 'https://example.com/m.png');
      expect(single.urlFor(EmoteScale.large), isNull, reason: 'an unmatched anchor must not invent scales');
    });
  });

  group('compaction', () {
    test('providers store one URL per emote', () {
      final bttv = BttvEmoteProvider.parseEmotes([
        {'id': '5f1f8a0f7a2c5a0f8a0f8a0f', 'code': 'SourPls'},
      ]).single;
      expect(bttv.smallUrl, isNull);
      expect(bttv.mediumUrl, 'https://cdn.betterttv.net/emote/5f1f8a0f7a2c5a0f8a0f8a0f/2x');
      expect(bttv.largeUrl, isNull);
      expect(bttv.urlFor(EmoteScale.large), endsWith('/3x'));

      final ffz = FfzEmoteProvider.parseEmote({
        'id': 42,
        'name': 'ZreknarF',
        'urls': {
          '1': '//cdn.frankerfacez.com/emote/42/1',
          '2': '//cdn.frankerfacez.com/emote/42/2',
          '4': '//cdn.frankerfacez.com/emote/42/4',
        },
      })!;
      expect(ffz.smallUrl, isNull, reason: 'the disk cache keeps one string per emote');
      expect(ffz.mediumUrl, 'https://cdn.frankerfacez.com/emote/42/2');
      expect(ffz.largeUrl, isNull);
      expect(ffz.urlFor(EmoteScale.small), 'https://cdn.frankerfacez.com/emote/42/1');
      expect(ffz.urlFor(EmoteScale.large), 'https://cdn.frankerfacez.com/emote/42/4');

      final sevenTv = SevenTvEmoteProvider.parseSingleEmote(
        _sevenTvItem(files: ['1x.webp', '2x.webp', '3x.webp', '4x.webp']),
      )!;
      expect(sevenTv.smallUrl, isNull);
      expect(sevenTv.mediumUrl, 'https://cdn.7tv.app/emote/7tv1/2x.webp');
      expect(sevenTv.largeUrl, isNull);
      expect(sevenTv.urlFor(EmoteScale.small), 'https://cdn.7tv.app/emote/7tv1/1x.webp');
      expect(sevenTv.urlFor(EmoteScale.large), 'https://cdn.7tv.app/emote/7tv1/4x.webp');
    });

    test('7tv without a 4x file keeps its 3x large', () {
      final emote = SevenTvEmoteProvider.parseSingleEmote(_sevenTvItem(files: ['1x.webp', '2x.webp', '3x.webp']))!;
      expect(emote.mediumUrl, 'https://cdn.7tv.app/emote/7tv1/2x.webp');
      expect(
        emote.largeUrl,
        'https://cdn.7tv.app/emote/7tv1/3x.webp',
        reason: 'the derived 4x would not exist, so the stored 3x stays',
      );
      expect(emote.urlFor(EmoteScale.large), 'https://cdn.7tv.app/emote/7tv1/3x.webp');
    });

    test('old flat JSON compacts on load and writes the minimum', () {
      final old = {
        'id': '123',
        'code': 'Kappa',
        'meta': {'type': 'twitch'},
        'smallUrl': 'https://static-cdn.jtvnw.net/emoticons/v2/123/static/dark/1.0',
        'mediumUrl': 'https://static-cdn.jtvnw.net/emoticons/v2/123/static/dark/2.0',
        'largeUrl': 'https://static-cdn.jtvnw.net/emoticons/v2/123/static/dark/3.0',
      };
      final restored = Emote.fromJson(old);
      expect(restored.smallUrl, isNull);
      expect(restored.mediumUrl, 'https://static-cdn.jtvnw.net/emoticons/v2/123/static/dark/2.0');
      expect(restored.largeUrl, isNull);
      final written = restored.toJson();
      expect(written.containsKey('smallUrl'), isFalse);
      expect(written.containsKey('largeUrl'), isFalse);
      expect(written['mediumUrl'], 'https://static-cdn.jtvnw.net/emoticons/v2/123/static/dark/2.0');
      final reread = Emote.fromJson(written);
      expect(
        reread.urlFor(EmoteScale.large),
        'https://static-cdn.jtvnw.net/emoticons/v2/123/static/dark/3.0',
        reason: 'caches written before compaction keep their render URLs',
      );
    });

    test('legacy scales map and minimal JSON both load', () {
      final legacy = Emote.fromJson({
        'id': 'legacy-scales',
        'code': 'Legacy',
        'meta': {'type': 'bttv'},
        'scales': {'small': 'https://example.com/1x.png', 'medium': 'https://example.com/2x.png'},
      });
      expect(legacy.smallUrl, 'https://example.com/1x.png');
      expect(legacy.mediumUrl, 'https://example.com/2x.png');
      expect(legacy.largeUrl, isNull);
      final minimal = Emote.fromJson(jsonDecode(jsonEncode(legacy.toJson())) as Map<String, dynamic>);
      expect(minimal.smallUrl, legacy.smallUrl, reason: 'unmatched shapes survive the disk cache untouched');
      expect(minimal.mediumUrl, legacy.mediumUrl);
    });
  });

  group('string interning', () {
    test('7tv creators share one instance across rows', () {
      EmoteStringIntern.clear();
      Map<String, dynamic> row(String id) => {
        'id': id,
        'code': 'E$id',
        'meta': {'type': 'sevenTv', 'creator': 'SomeCreator'},
        'mediumUrl': 'https://cdn.7tv.app/emote/$id/2x.webp',
      };
      final a = Emote.fromJson(row('a'));
      final b = Emote.fromJson(row('b'));
      expect(
        identical((a.meta as SevenTvMeta).creator, (b.meta as SevenTvMeta).creator),
        isTrue,
        reason: 'thousands of emotes share one instance per creator',
      );
      expect(a.toJson()['meta']['creator'], 'SomeCreator');
    });

    test('twitch owner channels share one instance across rows', () {
      EmoteStringIntern.clear();
      Map<String, dynamic> row(String id) => {
        'id': id,
        'code': 'Sub$id',
        'meta': {'type': 'twitch', 'kind': 'sub', 'ownerChannel': 'somechan'},
        'mediumUrl': 'https://static-cdn.jtvnw.net/emoticons/v2/$id/static/dark/2.0',
      };
      final a = Emote.fromJson(row('a'));
      final b = Emote.fromJson(row('b'));
      expect(
        identical((a.meta as TwitchMeta).ownerChannel, (b.meta as TwitchMeta).ownerChannel),
        isTrue,
        reason: 'a channel list shares one instance per owner',
      );
    });

    test('network rows intern creators too', () {
      EmoteStringIntern.clear();
      final a = SevenTvEmoteProvider.parseSingleEmote(_sevenTvItem(files: ['1x.webp', '2x.webp', '4x.webp']))!;
      final b = SevenTvEmoteProvider.parseSingleEmote(_sevenTvItem(files: ['1x.webp', '2x.webp', '4x.webp']))!;
      expect(
        identical((a.meta as SevenTvMeta).creator, (b.meta as SevenTvMeta).creator),
        isTrue,
        reason: 'fetched rows share one instance before they ever reach disk',
      );
    });

    test('clearing keeps equality and JSON keeps raw strings', () {
      EmoteStringIntern.clear();
      final a = Emote.fromJson({
        'id': 'a',
        'code': 'Ea',
        'meta': {'type': 'sevenTv', 'creator': 'SomeCreator'},
      });
      EmoteStringIntern.clear();
      final b = Emote.fromJson({
        'id': 'b',
        'code': 'Eb',
        'meta': {'type': 'sevenTv', 'creator': 'SomeCreator'},
      });
      expect(
        (a.meta as SevenTvMeta).creator,
        (b.meta as SevenTvMeta).creator,
        reason: 'clearing the table never changes what rows compare as',
      );
      expect(b.toJson()['meta']['creator'], 'SomeCreator');
    });
  });
}
