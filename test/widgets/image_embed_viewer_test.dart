import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ermchat/widgets/image_embed_viewer.dart';
import 'package:flutter/rendering.dart';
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
  testWidgets('the viewer keeps the photo aspect for images bigger than the screen', (tester) async {
    // Small images clamp to their own size and look fine. These are larger
    // than the decode box, so a forced two-dimension decode would squash them.
    var id = 0;
    for (final (w, h) in [(3000, 2000), (4000, 3000), (5000, 1000)]) {
      final bytes = await _encodedPng(tester, w, h);
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Center(
              child: TextButton(
                onPressed: () => showImageEmbedViewer(context, 'https://x/${id++}', bytes: bytes),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      final image = tester.widget<Image>(find.byType(Image)).image;
      await tester.runAsync(() => precacheImage(image, tester.element(find.byType(Image))));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final decoded = tester.widget<RawImage>(find.byType(RawImage)).image!;
      expect(decoded.width / decoded.height, closeTo(w / h, 0.01), reason: 'source ${w}x$h decoded');
      final render = tester.renderObject<RenderImage>(find.byType(RawImage));
      expect(render.size.width / render.size.height, closeTo(w / h, 0.01), reason: 'source ${w}x$h rendered');
      await tester.pumpWidget(const SizedBox());
    }
  });
}
