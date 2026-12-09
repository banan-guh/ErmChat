import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ermchat/models/twitch_message.dart';
import 'package:ermchat/widgets/chat_message_tile.dart';
import 'package:ermchat/widgets/image_embed_preview.dart';
import 'package:ermchat/widgets/row_gate.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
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

// A real PNG of [width]x[height], encoded by the engine.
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
      (_, _) async =>
          http.StreamedResponse(body.stream, 200, headers: {'content-type': contentType}, contentLength: contentLength),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImageEmbedPreview(url: 'https://kappa.lol/abc', maxWidth: 300, maxHeight: 120, client: client),
        ),
      ),
    );
    await tester.pump();
    return body;
  }

  // Seeds the in-memory bytes first, so a row preview needs no network.
  Future<void> seedEmbedBytes(WidgetTester tester, String url) async {
    final body = StreamController<List<int>>();
    // Not awaited: a cancelled stream's close never completes.
    addTearDown(() => unawaited(body.close()));
    final client = MockClient.streaming(
      (_, _) async => http.StreamedResponse(body.stream, 200, headers: {'content-type': 'image/png'}),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImageEmbedPreview(url: url, maxWidth: 300, maxHeight: 120, client: client),
        ),
      ),
    );
    body.add(_png);
    unawaited(body.close());
    await settle(tester);
    expect(ImageEmbedPreview.debugHasRecent(url), isTrue);
    await tester.pumpWidget(const SizedBox());
  }

  // Shows [bytes] and waits for the engine to decode them, so the test can
  // measure the painted image instead of the loading box.
  Future<ResizeImage> pumpEmbedBytes(WidgetTester tester, Uint8List bytes, String url) async {
    final body = StreamController<List<int>>();
    // Not awaited: a cancelled stream's close never completes.
    addTearDown(() => unawaited(body.close()));
    final client = MockClient.streaming(
      (_, _) async => http.StreamedResponse(body.stream, 200, headers: {'content-type': 'image/png'}),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: ImageEmbedPreview(url: url, maxWidth: 300, maxHeight: 120, client: client),
          ),
        ),
      ),
    );
    body.add(bytes);
    unawaited(body.close());
    await tester.pump();
    await tester.pump();
    final image = tester.widget<Image>(find.byType(Image)).image as ResizeImage;
    await tester.runAsync(() => precacheImage(image, tester.element(find.byType(Image))));
    await tester.pump();
    return image;
  }

  Future<ScrollController> pumpRetainedRow(
    WidgetTester tester, {
    required String url,
    required String messageId,
    required Set<RowGateState> gates,
    required void Function(void Function(String)?) captureToggle,
    double topSpacer = 0,
  }) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            controller: controller,
            child: Column(
              children: [
                if (topSpacer > 0) SizedBox(height: topSpacer),
                SizedBox(
                  height: 300,
                  child: RowGate(
                    gates: gates,
                    child: ChatMessageTile(
                      message: TwitchMessage(login: 'alice', text: url, channel: 'c', messageId: messageId),
                      channel: 'c',
                      surface: Colors.white,
                      textScale: 1.0,
                      showTimestamp: false,
                      showImages: true,
                      imageHeight: 120,
                      buildBadgeSpans: (_, _, {double badgeScale = 1.0}) => const [],
                      buildMessageSpans: (_, _, _, {colored = false, textScale = 1.0, onImageTap}) {
                        captureToggle(onImageTap);
                        return [TextSpan(text: url)];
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
    return controller;
  }

  testWidgets('videos are rejected by content type or by their first bytes', (tester) async {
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
    final untyped = await pumpPreview(tester, contentType: 'application/octet-stream', contentLength: 10000000);
    untyped.add(_mp4Head);
    await settle(tester);
    expect(untyped.hasListener, isFalse);
    expect(find.textContaining("Can't preview"), findsOneWidget);
  });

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

  testWidgets('the preview keeps the source aspect at any shape', (tester) async {
    // Shape of the source, and the shape the preview must paint.
    final shapes = <(String, Uint8List, double)>[
      for (final (w, h) in [(100, 100), (300, 200), (320, 180), (200, 300), (900, 1800), (2400, 1600), (2400, 480)])
        ('$w x $h', await _encodedPng(tester, w, h), w / h),
      // Orientation 6 rotates the stored 1200x800 into 800x1200.
      ('exif 6', File('test/fixtures/exif6.jpg').readAsBytesSync(), 800 / 1200),
    ];

    var index = 0;
    for (final (label, bytes, aspect) in shapes) {
      ImageEmbedPreview.debugClearRecent();
      final url = 'https://kappa.lol/aspect-${index++}';
      final provider = await pumpEmbedBytes(tester, bytes, url);
      expect(provider.height, isNull, reason: '$label decodes by width only');

      final decoded = tester.widget<RawImage>(find.byType(RawImage)).image!;
      expect(decoded.width / decoded.height, closeTo(aspect, 0.01), reason: '$label decoded');
      final render = tester.renderObject<RenderImage>(find.byType(RawImage));
      expect(render.size.width / render.size.height, closeTo(aspect, 0.01), reason: '$label rendered');
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('an open preview stays open when new chat rebuilds its row', (tester) async {
    const url = 'https://kappa.lol/abc.png';
    void Function(String)? toggle;
    Widget tile(Key key) => MaterialApp(
      home: Scaffold(
        body: ChatMessageTile(
          key: key,
          message: TwitchMessage(login: 'alice', text: url, channel: 'c', messageId: 'embed1'),
          channel: 'c',
          surface: Colors.white,
          textScale: 1.0,
          showTimestamp: false,
          showImages: true,
          buildBadgeSpans: (_, _, {double badgeScale = 1.0}) => const [],
          buildMessageSpans: (_, _, _, {colored = false, textScale = 1.0, onImageTap}) {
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
    expect(find.byType(ImageEmbedPreview), findsOneWidget, reason: 'a rebuilt row keeps its preview open');
  });

  testWidgets('a row past the retain margin releases its embed quietly', (tester) async {
    const url = 'https://kappa.lol/abc.png';
    await seedEmbedBytes(tester, url);

    final gates = <RowGateState>{};
    void Function(String)? toggle;
    final controller = await pumpRetainedRow(
      tester,
      url: url,
      messageId: 'embed2',
      gates: gates,
      captureToggle: (t) => toggle = t,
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

    // Reopen while retained, then dispose the row: dropping the embed must
    // not report through FlutterError.
    await seedEmbedBytes(tester, url);
    final retained = <RowGateState>{};
    void Function(String)? reopen;
    final nearController = await pumpRetainedRow(
      tester,
      url: url,
      messageId: 'embed-dispose',
      gates: retained,
      captureToggle: (t) => reopen = t,
      topSpacer: 400,
    );
    reopen!(url);
    await tester.pump();
    expect(find.byType(ImageEmbedPreview), findsOneWidget);

    // Offscreen but inside the retain margin, so the embed is still open.
    nearController.jumpTo(900);
    await tester.pump();
    syncRowGates(retained, nearController.position);
    await tester.pump();
    expect(find.byType(ImageEmbedPreview), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });
}
