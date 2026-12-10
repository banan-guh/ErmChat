// Decoded-frame capture keeps a bounded LRU of emotes and drops the oldest.
import 'package:ermchat/widgets/emote_url_provider.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late int savedMax;

  setUp(() {
    savedMax = EmoteUrlProvider.maxCapturedEmotes;
    EmoteUrlProvider.debugResetCapture();
    EmoteUrlProvider.maxCapturedEmotes = 3;
  });

  tearDown(() {
    EmoteUrlProvider.debugResetCapture();
    EmoteUrlProvider.maxCapturedEmotes = savedMax;
  });

  test('captured emotes stay bounded to the newest urls', () {
    for (var i = 0; i < 6; i++) {
      EmoteUrlProvider.debugSeedCaptured('https://capture.test/$i');
    }

    final captured = EmoteUrlProvider.debugCapturedEmotes;
    expect(
      captured,
      hasLength(3),
      reason: 'an unbounded frame cache holds a texture per emote and exhausts low-RAM devices',
    );
    expect(captured, [
      'https://capture.test/3',
      'https://capture.test/4',
      'https://capture.test/5',
    ], reason: 'the three newest emotes remain in touch order');
    for (final old in const ['https://capture.test/0', 'https://capture.test/1', 'https://capture.test/2']) {
      expect(captured, isNot(contains(old)), reason: 'the oldest emotes must drop their frames to stay bounded');
    }

    // Re-touching a captured emote refreshes its position, without a second entry.
    EmoteUrlProvider.debugSeedCaptured('https://capture.test/3');
    expect(EmoteUrlProvider.debugCapturedEmotes, [
      'https://capture.test/4',
      'https://capture.test/5',
      'https://capture.test/3',
    ], reason: 'a repeat touch moves the emote to the newest end without a duplicate');
    expect(EmoteUrlProvider.debugCapturedEmotes, hasLength(3));
  });
}
