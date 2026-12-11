import 'dart:io';
import 'dart:ui' as ui;

import 'package:clock/clock.dart';
import 'package:ermchat/services/emote_images.dart';
import 'package:ermchat/widgets/emote_url_provider.dart';
import 'package:ermchat/widgets/painted_username_text.dart';
import 'package:ermchat/widgets/seven_tv_paint_service.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

class _RealCountingService extends SevenTvPaintService {
  _RealCountingService() : super(gqlQuery: (_) async => null, images: EmoteImages());

  int shaderCalls = 0;

  @override
  Shader? shaderFor(SevenTvPaint paint, Size size) {
    shaderCalls++;
    return super.shaderFor(paint, size);
  }
}

class _CountingService extends SevenTvPaintService {
  _CountingService() : super(gqlQuery: (_) async => null);

  int shaderCalls = 0;

  @override
  Shader? shaderFor(SevenTvPaint paint, Size size) {
    shaderCalls++;
    return ui.Gradient.linear(Offset.zero, Offset(size.width, 0), const [Colors.red, Colors.blue]);
  }

  @override
  ValueListenable<ui.Image?>? frameTicker(SevenTvPaint paint) => null;
}

class _TrackingTicker extends ValueNotifier<ui.Image?> {
  _TrackingTicker() : super(null);

  int adds = 0;
  int removes = 0;

  @override
  void addListener(VoidCallback listener) {
    adds++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    removes++;
    super.removeListener(listener);
  }
}

class _TickerService extends SevenTvPaintService {
  _TickerService(this.ticker) : super(gqlQuery: (_) async => null);

  final _TrackingTicker ticker;

  @override
  ValueListenable<ui.Image?>? frameTicker(SevenTvPaint paint) => ticker;
}

const _animatedPaint = SevenTvPaint(
  id: 'a',
  name: 'a',
  layers: [
    SevenTvImagePaintLayer(
      images: [SevenTvPaintImage(url: 'https://paint.test/p/2x.webp', width: 128, height: 128, scale: 2)],
      opacity: 1,
    ),
  ],
  shadows: [],
);

const _gradientPaint = SevenTvPaint(
  id: 'g',
  name: 'g',
  layers: [
    SevenTvLinearGradientLayer(
      stops: [SevenTvPaintStop(at: 0, color: Colors.red)],
      angleDegrees: 90,
      repeating: false,
      opacity: 1,
    ),
  ],
  shadows: [],
);

const _imagePaint = SevenTvPaint(
  id: 'i',
  name: 'i',
  layers: [
    SevenTvImagePaintLayer(images: [SevenTvPaintImage(url: 'x', width: 16, height: 16, scale: 1)], opacity: 1),
  ],
  shadows: [],
);

Widget _harness(SevenTvPaintService service, SevenTvPaint paint, {Color baseColor = Colors.red}) {
  return MaterialApp(
    home: Scaffold(
      body: PaintedUsernameText(
        key: const Key('name'),
        service: service,
        paint: paint,
        text: 'alice',
        baseStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        fallbackColor: Colors.white,
        baseColor: baseColor,
      ),
    ),
  );
}

RenderCustomPaint _render(WidgetTester tester) => tester.renderObject<RenderCustomPaint>(
  find.descendant(of: find.byKey(const Key('name')), matching: find.byType(CustomPaint)),
);

CustomPainter _painter(WidgetTester tester) => _render(tester).painter!;

void _repaint(WidgetTester tester) {
  final render = _render(tester);
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  render.painter!.paint(canvas, render.size);
  recorder.endRecording().dispose();
}

bool _sameBytes(ByteData a, ByteData b) {
  if (a.lengthInBytes != b.lengthInBytes) return false;
  for (var i = 0; i < a.lengthInBytes; i++) {
    if (a.getUint8(i) != b.getUint8(i)) return false;
  }
  return true;
}

Future<ByteData> _namePixels(WidgetTester tester) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.descendant(of: find.byKey(const Key('name')), matching: find.byType(RepaintBoundary)),
  );
  final image = (await tester.runAsync(() => boundary.toImage()))!;
  final data = (await tester.runAsync(() async => (await image.toByteData())!))!;
  image.dispose();
  return data;
}

void main() {
  testWidgets('paints cache shaders and invalidate on visual change', (tester) async {
    final service = _CountingService();
    addTearDown(service.dispose);

    await tester.pumpWidget(_harness(service, _gradientPaint));
    final first = service.shaderCalls;
    expect(first, greaterThan(0));
    _repaint(tester);
    _repaint(tester);
    expect(service.shaderCalls, first);
    expect(find.bySemanticsLabel('alice'), findsOneWidget);

    await tester.pumpWidget(_harness(service, _imagePaint));
    final imageBase = service.shaderCalls;
    expect(imageBase, greaterThan(first));
    _repaint(tester);
    expect(service.shaderCalls, imageBase + 1);
    _repaint(tester);
    expect(service.shaderCalls, imageBase + 2);

    await tester.pumpWidget(_harness(service, _gradientPaint));
    final initial = service.shaderCalls;
    final old = _painter(tester);
    await tester.pumpWidget(_harness(service, _gradientPaint, baseColor: Colors.green));
    final updated = _painter(tester);
    expect(updated.shouldRepaint(old), isTrue);
    expect(service.shaderCalls, initial + 1);
    await tester.pumpWidget(_harness(service, _gradientPaint, baseColor: Colors.green));
    expect(service.shaderCalls, initial + 1);
  });

  testWidgets('a row rebuild keeps the paint ticker subscription', (tester) async {
    final ticker = _TrackingTicker();
    final service = _TickerService(ticker);
    addTearDown(() {
      service.dispose();
      ticker.dispose();
    });

    await tester.pumpWidget(_harness(service, _imagePaint));
    final adds = ticker.adds;
    final removes = ticker.removes;
    for (var i = 0; i < 10; i++) {
      await tester.pumpWidget(_harness(service, _imagePaint));
    }
    expect(ticker.adds, adds, reason: 'an identical rebuild must not resubscribe');
    expect(ticker.removes, removes, reason: 'an identical rebuild must not detach');
  });

  testWidgets('an animated paint repaints as its texture advances', (tester) async {
    final webp = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (_) async => webp;
    // Drive the paint decode cap from the fake clock so pumped time paces
    // texture frames instead of real wall time.
    EmoteUrlProvider.debugGridNowUs = () => clock.now().microsecondsSinceEpoch;
    final service = _RealCountingService();
    addTearDown(() {
      EmoteUrlProvider.debugFetchOverride = null;
      EmoteUrlProvider.debugResetGridClock();
      service.dispose();
      PaintingBinding.instance.imageCache
        ..clearLiveImages()
        ..clear();
    });

    // Lets one pending engine decode land. Texture frames never advance on
    // the fake clock alone, so each pump step pairs with one short real wait.
    Future<void> landDecode([int ms = 2]) => tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));

    await tester.pumpWidget(_harness(service, _animatedPaint));
    // Let the first frame decode and land.
    for (var i = 0; i < 200 && service.frameTicker(_animatedPaint)?.value == null; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      await landDecode(5);
    }
    final before = service.shaderCalls;
    var ticks = 0;
    void onTick() => ticks++;
    final probe = service.frameTicker(_animatedPaint)!..addListener(onTick);
    for (var i = 0; i < 100 && !(ticks > 5 && service.shaderCalls > before + 5); i++) {
      await tester.pump(const Duration(milliseconds: 16));
      await landDecode();
    }
    probe.removeListener(onTick);
    final first = await _namePixels(tester);
    var changed = false;
    for (var i = 0; i < 10 && !changed; i++) {
      final calls = service.shaderCalls;
      for (var j = 0; j < 30 && service.shaderCalls <= calls + 2; j++) {
        await tester.pump(const Duration(milliseconds: 16));
        await landDecode();
      }
      changed = !_sameBytes(first, await _namePixels(tester));
    }
    await tester.pumpWidget(const SizedBox());
    expect(ticks, greaterThan(5), reason: 'the texture must keep advancing');
    expect(service.shaderCalls, greaterThan(before + 5), reason: 'texture frames must reach the painter');
    expect(changed, isTrue, reason: 'the painted name must change as the texture advances');
  });
}
