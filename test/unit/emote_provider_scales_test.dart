import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/services/emote_providers/twitch_emotes.dart';

class _FakeHttpOverrides extends HttpOverrides {
  final Map<String, String> responses;
  final Map<String, int> statuses;
  _FakeHttpOverrides(this.responses, {this.statuses = const {}});

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _FakeHttpClient(responses, statuses);
}

class _FakeHttpClient implements HttpClient {
  final Map<String, String> responses;
  final Map<String, int> statuses;
  _FakeHttpClient(this.responses, this.statuses);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _FakeHttpClientRequest(
        responses[url.toString()] ?? '',
        statuses[url.toString()] ?? 200,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeHttpClientRequest implements HttpClientRequest {
  _FakeHttpClientRequest(this.body, [this.status = 200]);

  final String body;
  final int status;
  final _FakeHttpHeaders _headers = _FakeHttpHeaders();

  @override
  HttpHeaders get headers => _headers;

  @override
  int contentLength = 0;

  @override
  bool followRedirects = true;

  @override
  int maxRedirects = 5;

  @override
  bool persistentConnection = true;

  @override
  Future<HttpClientResponse> addStream(Stream<List<int>> stream) async {
    await stream.drain<void>();
    return _FakeHttpClientResponse(body, status);
  }

  @override
  Future<HttpClientResponse> close() async =>
      _FakeHttpClientResponse(body, status);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeHttpClientResponse implements HttpClientResponse {
  _FakeHttpClientResponse(this.body, [this._status = 200]);

  final String body;
  final int _status;

  @override
  int get statusCode => _status;

  @override
  int get contentLength => body.length;

  @override
  HttpHeaders get headers => _FakeHttpHeaders();

  @override
  bool get isRedirect => false;

  @override
  bool get persistentConnection => true;

  @override
  String get reasonPhrase => 'OK';

  @override
  List<RedirectInfo> get redirects => [];

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.value(utf8.encode(body)).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _values = {};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = [value.toString()];
  }

  @override
  void forEach(void Function(String name, List<String> values) f) {
    _values.forEach(f);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

Map<String, dynamic> _emoteJson(String id, List<String> scales) {
  return {
    'id': id,
    'name': 'Emote$id',
    'format': ['static'],
    'scale': scales,
    'theme_mode': ['light'],
    'owner_id': 'owner-1',
    'tier': '3',
    'emote_type': 'subscriptions',
  };
}

String _url(String id, String scale) =>
    'https://static-cdn.jtvnw.net/emoticons/v2/$id/static/light/$scale';

void main() {
  tearDown(() => HttpOverrides.global = null);

  group('TwitchEmoteProvider scales', () {
    const globalUrl = 'https://api.twitch.tv/helix/chat/emotes/global';

    Future<List<Emote>> fetchGlobal({List<Map<String, dynamic>>? data}) {
      HttpOverrides.global = _FakeHttpOverrides({
        globalUrl: jsonEncode({
          'data':
              data ??
              [
                _emoteJson('1', ['1.0', '2.0', '3.0']),
              ],
        }),
      });
      return TwitchEmoteProvider.fetchGlobal();
    }

    test('maps tier and emote_type to TwitchEmoteKind', () async {
      Map<String, dynamic> item(
        String id,
        String name, {
        String? tier,
        String? emoteType,
      }) => {
        'id': id,
        'name': name,
        'format': ['static'],
        'scale': ['2.0'],
        'theme_mode': ['light'],
        'tier': ?tier,
        'emote_type': ?emoteType,
      };

      final result = await fetchGlobal(
        data: [
          item('s', 'Sub', tier: '3', emoteType: 'subscriptions'),
          item('f', 'Follower', emoteType: 'follower'),
          item('ft', 'FollowerTier', tier: '1', emoteType: 'follower'),
          item('b', 'Bits', emoteType: 'bitstier'),
          item('bt', 'BitsTier', tier: '1', emoteType: 'bitstier'),
          item('p', 'Prime', emoteType: 'prime'),
          item('h', 'HypeTrain', emoteType: 'hypetrain'),
          item('d', 'Default'),
          item('t', 'TierOnly', tier: 'notanumber'),
          item('e', 'EmptyTier', tier: ''),
          item('bs', 'BlankSub', tier: '', emoteType: 'subscriptions'),
          item('bb', 'BlankBits', tier: '', emoteType: 'bitstier'),
        ],
      );

      TwitchMeta metaOf(String code) =>
          result.firstWhere((e) => e.code == code).meta as TwitchMeta;

      expect(metaOf('Sub').kind, TwitchEmoteKind.sub);
      expect(metaOf('Sub').subTier, 3);
      expect(metaOf('Follower').kind, TwitchEmoteKind.follower);
      expect(metaOf('FollowerTier').kind, TwitchEmoteKind.follower);
      expect(metaOf('FollowerTier').subTier, isNull);
      expect(metaOf('Bits').kind, TwitchEmoteKind.bits);
      expect(metaOf('BitsTier').kind, TwitchEmoteKind.bits);
      expect(metaOf('BitsTier').subTier, isNull);
      expect(metaOf('Prime').kind, TwitchEmoteKind.standard);
      expect(metaOf('HypeTrain').kind, TwitchEmoteKind.standard);
      expect(metaOf('HypeTrain').hypeTrain, isTrue);
      expect(metaOf('Prime').hypeTrain, isFalse);
      expect(metaOf('Default').kind, TwitchEmoteKind.standard);
      expect(metaOf('TierOnly').kind, TwitchEmoteKind.sub);
      expect(metaOf('TierOnly').subTier, isNull);
      expect(
        metaOf('EmptyTier').kind,
        TwitchEmoteKind.standard,
        reason: 'a blank tier is no tier, not a lock',
      );
      expect(metaOf('BlankSub').kind, TwitchEmoteKind.sub);
      expect(metaOf('BlankBits').kind, TwitchEmoteKind.bits);
    });

    test(
      'a signed-in refusal throws instead of reading as no emotes',
      () async {
        const url =
            'https://api.twitch.tv/helix/chat/emotes?broadcaster_id=123';
        HttpOverrides.global = _FakeHttpOverrides(
          {url: '{"error":"Unauthorized"}'},
          statuses: {url: 401},
        );
        await expectLater(
          TwitchEmoteProvider.fetchChannel(
            '123',
            accessToken: 'token',
            channelName: 'test',
          ),
          throwsA(isA<HttpException>()),
        );
      },
    );

    test('an anonymous refusal stays an empty list', () async {
      const url = 'https://api.twitch.tv/helix/chat/emotes?broadcaster_id=123';
      HttpOverrides.global = _FakeHttpOverrides(
        {url: '{"error":"Unauthorized"}'},
        statuses: {url: 401},
      );
      expect(
        await TwitchEmoteProvider.fetchChannel('123', channelName: 'test'),
        isEmpty,
      );
    });
  });

  group('TwitchEmoteProvider global unlockables', () {
    const unlockUrl =
        'https://api.twitch.tv/helix/chat/emotes?broadcaster_id=0';

    Future<List<Emote>> fetchUnlockable() {
      HttpOverrides.global = _FakeHttpOverrides({
        unlockUrl: jsonEncode({
          'data': [
            {
              'id': 'prime1',
              'name': 'PrimePride',
              'format': ['static'],
              'scale': ['1.0', '2.0', '3.0'],
              'theme_mode': ['light'],
              'emote_type': 'prime',
            },
            {
              'id': 'crepeBet',
              'name': 'crepeBet',
              'format': ['static'],
              'scale': ['1.0', '2.0', '3.0'],
              'theme_mode': ['light'],
              'emote_type': 'follower',
              'tier': '1',
            },
          ],
        }),
      });
      return TwitchEmoteProvider.fetchGlobalUnlockable();
    }

    test('parses unlockables and drops channel followers', () async {
      final result = await fetchUnlockable();
      expect(result, hasLength(1));
      final emote = result.single;
      expect(emote.code, 'PrimePride');
      expect(emote.scope, EmoteScope.global);
      expect((emote.meta as TwitchMeta).kind, TwitchEmoteKind.standard);
      expect(emote.scales[EmoteScale.medium], _url('prime1', '2.0'));
    });

    test('user emotes keys follower by owner id', () async {
      const url = 'https://api.twitch.tv/helix/chat/emotes/user?user_id=viewer';
      HttpOverrides.global = _FakeHttpOverrides({
        url: jsonEncode({
          'data': [
            {
              'id': 'f1',
              'name': 'toemaSus',
              'format': ['static'],
              'scale': ['1.0', '2.0', '3.0'],
              'theme_mode': ['light'],
              'emote_type': 'follower',
              'owner_id': 'toma-id',
              'emote_set_id': 'toma-set',
            },
          ],
          'pagination': {},
        }),
      });
      final result = await TwitchEmoteProvider.fetchUserEmotes('viewer');
      expect(result.keys, ['toma-id']);
      final emote = result['toma-id']!.single;
      expect(emote.code, 'toemaSus');
      expect(emote.scope, EmoteScope.channel);
      expect((emote.meta as TwitchMeta).kind, TwitchEmoteKind.follower);
      expect((emote.meta as TwitchMeta).ownerId, 'toma-id');
    });
  });
}

