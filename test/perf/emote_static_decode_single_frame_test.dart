// A still decodes exactly one frame, so a static emote never pays for a
// multi-frame codec or leaves a second texture behind.
import 'package:ermchat/widgets/emote_decode.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  testWidgets('static png decodes one frame and reports not animated', (tester) async {
    final bytes = img.encodePng(img.Image(width: 8, height: 8));

    final first = await tester.runAsync(() => decodeEmoteBytes(bytes));
    expect(first, isNotNull);
    expect(first!.frames, hasLength(1), reason: 'a still must not expand into a frame list');
    expect(first.isAnimated, isFalse, reason: 'the renderer decides playback from this flag');
    expect(first.durations, hasLength(1), reason: 'one frame carries one duration');
    expect(first.frames.single.width, 8, reason: 'decode must keep the authored width');
    expect(first.frames.single.height, 8, reason: 'decode must keep the authored height');

    final second = await tester.runAsync(() => decodeEmoteBytes(bytes));
    expect(second, isNotNull);
    expect(second!.frames, hasLength(1), reason: 'a repeated decode is still a still');
    expect(identical(second.frames.single, first.frames.single), isFalse, reason: 'decodes own their images');

    for (final frame in first.frames) {
      frame.dispose();
    }
    for (final frame in second.frames) {
      frame.dispose();
    }
  });
}
