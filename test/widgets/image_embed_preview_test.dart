import 'dart:async';
import 'dart:typed_data';

import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/widgets/chat_message_tile.dart';
import 'package:ermchat/widgets/image_embed_preview.dart';
import 'package:ermchat/widgets/row_gate.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// 1x1 PNG.
final _png = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, //
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

// First bytes of an MP4: size, then 'ftyp'.
final _mp4Head = Uint8List.fromList([
  0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D, //
]);

void main() {
  // Stream events land in microtasks; the second pump paints their setState.
  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump();
  }

  setUp(() {
    ImageEmbedPreview.debugClearRecent();
  });

  Future<StreamController<List<int>>> pumpPreview(
    WidgetTester tester, {
    required String contentType,
    int? contentLength,
  }) async {
    final body = StreamController<List<int>>();
    // Not awaited: a cancelled stream's close never completes.
    addTearDown(() => unawaited(body.close()));
    final client = MockClient.streaming(
      (_, _) async => http.StreamedResponse(
        body.stream,
        200,
        headers: {'content-type': contentType},
        contentLength: contentLength,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImageEmbedPreview(
            url: 'https://kappa.lol/abc',
            maxWidth: 300,
            maxHeight: 120,
            client: client,
          ),
        ),
      ),
    );
    await tester.pump();
    return body;
  }

  testWidgets('videos are rejected by content type or by their first bytes', (
    tester,
  ) async {
    expect(embedTypeMayBeImage('image/gif'), isTrue);
    expect(embedTypeMayBeImage(''), isTrue);
    expect(embedTypeMayBeImage('application/octet-stream'), isTrue);
    expect(embedTypeMayBeImage('video/mp4'), isFalse);
    expect(embedTypeMayBeImage('text/html; charset=utf-8'), isFalse);
    expect(sniffEmbedImage(_png), isTrue);
    expect(sniffEmbedImage(_mp4Head), isFalse);
    expect(sniffEmbedImage(Uint8List(4)), isNull);

    final typed = await pumpPreview(tester, contentType: 'video/mp4');
    expect(typed.hasListener, isFalse);
    expect(find.textContaining('video/mp4'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.pumpWidget(const SizedBox());
    final untyped = await pumpPreview(
      tester,
      contentType: 'application/octet-stream',
      contentLength: 10000000,
    );
    untyped.add(_mp4Head);
    await settle(tester);
    expect(untyped.hasListener, isFalse);
    expect(find.textContaining("Can't preview"), findsOneWidget);
  });

  testWidgets(
    'counts progress, decodes at the preview width, and reopens memory-only',
    (tester) async {
      final body = await pumpPreview(
        tester,
        contentType: 'image/png',
        contentLength: _png.length * 2,
      );
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      body.add(_png);
      await settle(tester);
      expect(find.text('50%'), findsOneWidget);

      body.add(Uint8List(_png.length));
      unawaited(body.close());
      await settle(tester);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(ImageEmbedPreview.debugHasRecent('https://kappa.lol/abc'), isTrue);

      // The decode is capped to the preview width, not the native size.
      // Height stays null so the photo keeps its aspect; passing both
      // would force it into the box aspect (portrait renders squashed).
      final dpr = tester.view.devicePixelRatio;
      final provider = tester.widget<Image>(find.byType(Image)).image;
      expect(provider, isA<ResizeImage>());
      expect((provider as ResizeImage).width, (300 * dpr).round());
      expect(provider.height, isNull);

      // Collapse and expand again: the bytes are still in memory, no fetch.
      await tester.pumpWidget(const SizedBox());
      await pumpPreview(tester, contentType: 'image/png');
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(Image), findsOneWidget);
    },
  );

  testWidgets('forgetting a url drops its bytes', (tester) async {
    const url = 'https://kappa.lol/abc';
    final body = await pumpPreview(tester, contentType: 'image/png');
    body.add(_png);
    unawaited(body.close());
    await settle(tester);
    expect(ImageEmbedPreview.debugHasRecent(url), isTrue);

    ImageEmbedPreview.forget(url);
    expect(ImageEmbedPreview.debugHasRecent(url), isFalse);
  });

  testWidgets('an open preview stays open when new chat rebuilds its row', (
    tester,
  ) async {
    const url = 'https://kappa.lol/abc.png';
    void Function(String)? toggle;
    Widget tile(Key key) => MaterialApp(
      home: Scaffold(
        body: ChatMessageTile(
          key: key,
          message: TwitchMessage(
            login: 'alice',
            text: url,
            channel: 'c',
            messageId: 'embed1',
          ),
          channel: 'c',
          surface: Colors.white,
          textScale: 1.0,
          showTimestamp: false,
          showImages: true,
          buildBadgeSpans: (_, _, {double badgeScale = 1.0}) => const [],
          buildMessageSpans:
              (_, _, _, {colored = false, textScale = 1.0, onImageTap}) {
                toggle = onImageTap;
                return const [TextSpan(text: url)];
              },
          bodyIsCached: (_, _) => false,
        ),
      ),
    );
    await tester.pumpWidget(tile(const ValueKey(1)));
    toggle!(url);
    await tester.pump();
    expect(find.byType(ImageEmbedPreview), findsOneWidget);
    // A new key stands in for the row losing its element to an arrival.
    await tester.pumpWidget(tile(const ValueKey(2)));
    expect(
      find.byType(ImageEmbedPreview),
      findsOneWidget,
      reason: 'a rebuilt row keeps its preview open',
    );
  });

  testWidgets('a row past the retain margin drops its open embed', (
    tester,
  ) async {
    const url = 'https://kappa.lol/abc.png';

    // Seed the in-memory bytes first, so the row's preview needs no network.
    final body = StreamController<List<int>>();
    addTearDown(() => unawaited(body.close()));
    final client = MockClient.streaming(
      (_, _) async => http.StreamedResponse(
        body.stream,
        200,
        headers: {'content-type': 'image/png'},
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImageEmbedPreview(
            url: url,
            maxWidth: 300,
            maxHeight: 120,
            client: client,
          ),
        ),
      ),
    );
    body.add(_png);
    unawaited(body.close());
    await settle(tester);
    expect(ImageEmbedPreview.debugHasRecent(url), isTrue);
    await tester.pumpWidget(const SizedBox());

    final gates = <RowGateState>{};
    final controller = ScrollController();
    addTearDown(controller.dispose);
    void Function(String)? toggle;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            controller: controller,
            child: Column(
              children: [
                SizedBox(
                  height: 300,
                  child: RowGate(
                    gates: gates,
                    child: ChatMessageTile(
                      message: TwitchMessage(
                        login: 'alice',
                        text: url,
                        channel: 'c',
                        messageId: 'embed2',
                      ),
                      channel: 'c',
                      surface: Colors.white,
                      textScale: 1.0,
                      showTimestamp: false,
                      showImages: true,
                      imageHeight: 120,
                      buildBadgeSpans: (_, _, {double badgeScale = 1.0}) =>
                          const [],
                      buildMessageSpans:
                          (
                            _,
                            _,
                            _, {
                            colored = false,
                            textScale = 1.0,
                            onImageTap,
                          }) {
                            toggle = onImageTap;
                            return const [TextSpan(text: url)];
                          },
                      bodyIsCached: (_, _) => false,
                    ),
                  ),
                ),
                const SizedBox(height: 3000),
              ],
            ),
          ),
        ),
      ),
    );
    toggle!(url);
    await tester.pump();
    expect(find.byType(ImageEmbedPreview), findsOneWidget);
    final provider = tester.widget<Image>(find.byType(Image)).image;
    final cacheKey = await provider.obtainKey(ImageConfiguration.empty);
    final imageCache = PaintingBinding.instance.imageCache;
    expect(imageCache.containsKey(cacheKey), isTrue);

    // Offscreen but close: the embed stays, so a short scroll keeps it.
    controller.jumpTo(500);
    await tester.pump();
    syncRowGates(gates, controller.position);
    await tester.pump();
    expect(find.byType(ImageEmbedPreview), findsOneWidget);

    // Past the margin the row collapses and releases its bytes and pixels.
    controller.jumpTo(2000);
    await tester.pump();
    syncRowGates(gates, controller.position);
    await tester.pump();
    expect(find.byType(ImageEmbedPreview), findsNothing);
    expect(ImageEmbedPreview.debugHasRecent(url), isFalse);
    expect(imageCache.containsKey(cacheKey), isFalse);
  });

  testWidgets('disposing an offscreen retained row drops its embed quietly', (
    tester,
  ) async {
    const url = 'https://kappa.lol/dispose.png';

    // Seed the bytes so the row needs no network.
    final body = StreamController<List<int>>();
    addTearDown(() => unawaited(body.close()));
    final client = MockClient.streaming(
      (_, _) async => http.StreamedResponse(
        body.stream,
        200,
        headers: {'content-type': 'image/png'},
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImageEmbedPreview(
            url: url,
            maxWidth: 300,
            maxHeight: 120,
            client: client,
          ),
        ),
      ),
    );
    body.add(_png);
    unawaited(body.close());
    await settle(tester);
    expect(ImageEmbedPreview.debugHasRecent(url), isTrue);
    await tester.pumpWidget(const SizedBox());

    final gates = <RowGateState>{};
    final controller = ScrollController();
    addTearDown(controller.dispose);
    void Function(String)? toggle;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            controller: controller,
            child: Column(
              children: [
                const SizedBox(height: 400),
                SizedBox(
                  height: 300,
                  child: RowGate(
                    gates: gates,
                    child: ChatMessageTile(
                      message: TwitchMessage(
                        login: 'alice',
                        text: url,
                        channel: 'c',
                        messageId: 'embed-dispose',
                      ),
                      channel: 'c',
                      surface: Colors.white,
                      textScale: 1.0,
                      showTimestamp: false,
                      showImages: true,
                      imageHeight: 120,
                      buildBadgeSpans: (_, _, {double badgeScale = 1.0}) =>
                          const [],
                      buildMessageSpans:
                          (
                            _,
                            _,
                            _, {
                            colored = false,
                            textScale = 1.0,
                            onImageTap,
                          }) {
                            toggle = onImageTap;
                            return const [TextSpan(text: url)];
                          },
                      bodyIsCached: (_, _) => false,
                    ),
                  ),
                ),
                const SizedBox(height: 3000),
              ],
            ),
          ),
        ),
      ),
    );
    toggle!(url);
    await tester.pump();
    expect(find.byType(ImageEmbedPreview), findsOneWidget);

    // Offscreen but inside the retain margin, so the embed is still open.
    controller.jumpTo(900);
    await tester.pump();
    syncRowGates(gates, controller.position);
    await tester.pump();
    expect(find.byType(ImageEmbedPreview), findsOneWidget);

    // Disposing the row must drop the embed without setState on a defunct
    // element.
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });
}
