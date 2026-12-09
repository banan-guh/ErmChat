import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/services/emote_manager.dart';
import 'package:ermchat/services/third_party_badge_service.dart';
import 'package:ermchat/services/twitch_badge_service.dart';
import 'package:ermchat/widgets/message_builder.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

Future<Uint8List> _encodedPng(WidgetTester tester, int width, int height) async {
  final bytes = await tester.runAsync(() async {
    final recorder = ui.PictureRecorder();
    Canvas(
      recorder,
    ).drawRect(Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()), Paint()..color = const Color(0xFF3366CC));
    final image = await recorder.endRecording().toImage(width, height);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return data!.buffer.asUint8List();
  });
  return bytes!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final responses = <String, Uint8List>{};

  setUp(responses.clear);

  tearDown(() {
    PaintingBinding.instance.imageCache.clear();
  });

  MessageBuilder makeBuilder() => MessageBuilder(
    emoteSource: EmoteManager(),
    badgeService: TwitchBadgeService(),
    thirdPartyBadgeService: ThirdPartyBadgeService(),
    onShowEmoteSheet: (_) {},
  )..showGifs = true;

  testWidgets('inline GIFs keep the source aspect in the fixed box', (tester) async {
    debugNetworkImageHttpClientProvider = () => _CannedHttpClient(responses);
    try {
      var id = 0;
      for (final (w, h) in [(400, 400), (600, 400), (240, 400), (1000, 200), (100, 100)]) {
        final url = 'https://media.test/gif-${id++}.png';
        responses[url] = await _encodedPng(tester, w, h);
        final msg = TwitchMessage(
          login: 'alice',
          text: 'g',
          channel: 'c',
          messageId: 'gif$id',
          gifAttachments: [GifAttachment(gifId: 'gif$id', url: url, startIndex: 0, endIndex: 1)],
        );
        final spans = makeBuilder().buildMessageSpans(msg, 'c', Colors.white);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(child: Text.rich(TextSpan(children: spans))),
            ),
          ),
        );
        final imageWidget = tester.widget<Image>(find.byType(Image));
        await tester.runAsync(() => precacheImage(imageWidget.image, tester.element(find.byType(Image))));
        await tester.pump();

        // contain cannot recover a bitmap that the decode already squashed, so
        // the decoded frame itself must match the source.
        final decoded = tester.widget<RawImage>(find.byType(RawImage)).image!;
        expect(decoded.width / decoded.height, closeTo(w / h, 0.01), reason: 'source ${w}x$h');
        await tester.pumpWidget(const SizedBox());
      }
    } finally {
      debugNetworkImageHttpClientProvider = null;
    }
  });
}

/// Serves one canned body per URL, enough for [NetworkImage] in tests.
class _CannedHttpClient implements HttpClient {
  _CannedHttpClient(this.responses);

  final Map<String, Uint8List> responses;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _CannedRequest(responses[url.toString()]!);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _CannedRequest implements HttpClientRequest {
  _CannedRequest(this.bytes);

  final Uint8List bytes;
  final _CannedHeaders _headers = _CannedHeaders();

  @override
  HttpHeaders get headers => _headers;

  @override
  Future<HttpClientResponse> close() async => _CannedResponse(bytes);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _CannedResponse implements HttpClientResponse {
  _CannedResponse(this.bytes);

  final Uint8List bytes;

  @override
  int get statusCode => 200;

  @override
  int get contentLength => bytes.length;

  @override
  HttpClientResponseCompressionState get compressionState => HttpClientResponseCompressionState.notCompressed;

  @override
  HttpHeaders get headers => _CannedHeaders();

  @override
  bool get isRedirect => false;

  @override
  bool get persistentConnection => true;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<List<int>>.value(bytes).listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _CannedHeaders implements HttpHeaders {
  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
