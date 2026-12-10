// Chat caps fetches at the tier's scale while a cached better scale can render.
import 'package:flutter_test/flutter_test.dart';

import 'package:ermchat/emotes/emote.dart';
import 'package:ermchat/emotes/emote_picker.dart';
import 'package:ermchat/models/emote_fetch_tier.dart';

const _small = 'https://example.com/kappa-1x.png';
const _medium = 'https://example.com/kappa-2x.png';
const _large = 'https://example.com/kappa-4x.png';

Emote _kappa() => const Emote(
  id: 'kappa',
  code: 'Kappa',
  meta: BttvMeta(),
  scales: {EmoteScale.small: _small, EmoteScale.medium: _medium, EmoteScale.large: _large},
);

void main() {
  final emote = _kappa();

  test('low tier chat downloads the small asset', () {
    final picked = EmotePicker.resolve(emote, EmoteSurface.chat, EmoteFetchTier.low, (_) => false);
    expect(picked?.url, _small, reason: 'low tier downloads 1x');
    expect(picked?.placeholder, isNull, reason: 'nothing is cached yet');
  });

  test('high tier chat never downloads the large asset', () {
    final picked = EmotePicker.resolve(emote, EmoteSurface.chat, EmoteFetchTier.high, (url) => url == _medium);
    expect(picked?.url, _medium, reason: 'chat caps at 2x');
    expect(picked?.url, isNot(_large), reason: 'chat caps at 2x');
  });

  test('cached large satisfies low tier chat without a small fetch', () {
    final picked = EmotePicker.resolve(emote, EmoteSurface.chat, EmoteFetchTier.low, (url) => url == _large);
    expect(picked?.url, _large, reason: 'a cached better scale wins');
    expect(picked?.placeholder, isNull, reason: 'no small asset is fetched');
  });

  test('high tier card resolves the large asset', () {
    final picked = EmotePicker.resolve(emote, EmoteSurface.card, EmoteFetchTier.high, (_) => false);
    expect(picked?.url, _large, reason: 'the card may pick 4x on high');
  });

  test('download target follows surface and tier', () {
    expect(
      EmotePicker.downloadTarget(emote, EmoteSurface.chat, EmoteFetchTier.high),
      _medium,
      reason: 'chat caps at 2x',
    );
    expect(
      EmotePicker.downloadTarget(emote, EmoteSurface.card, EmoteFetchTier.high),
      _large,
      reason: 'the card may fetch 4x on high',
    );
  });
}
