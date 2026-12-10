// The decoded-image cache honors the byte budget the low-RAM tier applies:
// entries past the cap are evicted instead of accumulating decoded frames.
import 'dart:io';

import 'package:ermchat/widgets/emote_decode.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('decoded-image cache evicts entries under a low-tier byte cap', (tester) async {
    final data = await tester.runAsync(() {
      final bytes = File('test/fixtures/7tv_transparent_2x.webp').readAsBytesSync();
      return decodeEmoteBytes(bytes);
    });
    final frame = data!.frames.first;
    addTearDown(() {
      for (final image in data.frames) {
        image.dispose();
      }
    });

    final cache = PaintingBinding.instance.imageCache;
    final oldSize = cache.maximumSize;
    final oldBytes = cache.maximumSizeBytes;
    addTearDown(() {
      cache.clear();
      cache.clearLiveImages();
      cache.maximumSize = oldSize;
      cache.maximumSizeBytes = oldBytes;
    });

    // The low-tier byte cap, with a count cap loose enough not to bind.
    cache.maximumSize = 160;
    cache.maximumSizeBytes = 32 << 20;

    // The fixture decodes to 64x64: 16KB a frame. Fill past a 24KB cap with
    // distinct keys so the eviction is about bytes, not the count.
    cache.maximumSizeBytes = 24 * 1024;
    for (var i = 0; i < 3; i++) {
      cache.putIfAbsent(
        'low-tier-$i',
        () => OneFrameImageStreamCompleter(SynchronousFuture(ImageInfo(image: frame.clone(), scale: 1.0))),
      );
    }

    expect(
      cache.currentSizeBytes,
      lessThanOrEqualTo(cache.maximumSizeBytes),
      reason: 'the low-tier byte cap must evict decoded frames instead of accumulating them',
    );
    expect(cache.currentSize, lessThanOrEqualTo(160), reason: 'the count cap stays loose while bytes bind');
  });
}
