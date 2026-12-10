// The count cap binds even when bytes are tiny: three emotes at cap two
// leave at most two cached entries.
import 'dart:io';

import 'package:ermchat/services/emote_images.dart';
import 'package:ermchat/widgets/emote_url_provider.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    EmoteUrlProvider.loadBackoff.clear();
    EmoteUrlProvider.debugFetchOverride = null;
  });

  tearDown(() async {
    EmoteUrlProvider.debugFetchOverride = null;
    PaintingBinding.instance.imageCache.clearLiveImages();
    PaintingBinding.instance.imageCache.clear();
  });

  testWidgets('image cache count cap binds independent of bytes', (tester) async {
    final cache = PaintingBinding.instance.imageCache;
    final oldSize = cache.maximumSize;
    final oldBytes = cache.maximumSizeBytes;
    addTearDown(() {
      cache.maximumSize = oldSize;
      cache.maximumSizeBytes = oldBytes;
    });
    cache.maximumSize = 2;
    cache.maximumSizeBytes = 64 << 20;

    final gif = File('test/fixtures/7tv_kiss_2x.gif').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (url) async => gif;

    final images = EmoteImages();
    Future<void> loadOne(String url) async {
      final stream = EmoteUrlProvider(url, images: images).resolve(ImageConfiguration.empty);
      final listener = ImageStreamListener((_, _) {});
      stream.addListener(listener);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      for (var i = 0; i < 20 && !EmoteUrlProvider.hasFrames(url); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump();
      }
      expect(EmoteUrlProvider.hasFrames(url), isTrue, reason: 'each fixture must deliver its first frame');
      stream.removeListener(listener);
    }

    const first = 'https://example.com/count-first.gif';
    await loadOne(first);
    await loadOne('https://example.com/count-second.gif');
    await loadOne('https://example.com/count-third.gif');

    expect(cache.currentSize, lessThanOrEqualTo(2), reason: 'three tiny emotes exceed a count cap of two');
    expect(
      cache.currentSizeBytes,
      lessThanOrEqualTo(cache.maximumSizeBytes),
      reason: 'the byte cap stays loose while the count cap binds',
    );
    expect(
      EmoteUrlProvider.liveCount,
      lessThanOrEqualTo(3),
      reason: 'the count cap must not spawn extra live completers',
    );
  });
}
