import 'dart:async';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ermchat/services/cache_db.dart';
import 'package:ermchat/services/emote_images.dart';
import 'package:ermchat/services/seven_tv_event_client.dart';
import 'package:ermchat/widgets/seven_tv_paint_service.dart';
import 'package:ermchat/widgets/emote_url_provider.dart';

Map<String, dynamic> _paintItem(String id, String name, Map<String, dynamic> data) => {
  'id': id,
  'name': name,
  'data': data,
};

final _linearData = {
  'layers': [
    {
      'opacity': 1.0,
      'ty': {
        '__typename': 'PaintLayerTypeLinearGradient',
        'angle': 180,
        'repeating': false,
        'stops': [
          {
            'at': 0.0,
            'color': {'hex': '#FF0000FF'},
          },
          // Duplicate position: a hard edge the renderer must keep.
          {
            'at': 0.5,
            'color': {'hex': '#00FF00FF'},
          },
          {
            'at': 0.5,
            'color': {'hex': '#0000FFFF'},
          },
          {
            'at': 1.0,
            'color': {'hex': '#FFFFFFFF'},
          },
        ],
      },
    },
  ],
  'shadows': [
    {
      'blur': 0.1,
      'offsetX': 1.0,
      'offsetY': -1.0,
      'color': {'hex': '#10203040'},
    },
  ],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SevenTvPaintService user resolution', () {
    test('a live paint clears an earlier user lookup failure', () {
      fakeAsync((async) {
        late DateTime clock;
        clock = DateTime(2026, 1, 1);
        var userQueries = 0;
        final service =
            SevenTvPaintService(
                gqlQuery: (query) async {
                  if (query.contains('{ paints')) return null;
                  userQueries++;
                  return null;
                },
                now: () => clock,
              )
              ..addPaintForTesting(const SevenTvPaint(id: 'p1', name: 'Known', layers: [], shadows: []))
              ..enabled = true;
        async.flushMicrotasks();

        service.lookup('111');
        unawaited(service.flushForTesting());
        expect(service.lookup('111'), isNull);
        expect(userQueries, 1);

        clock = clock.add(const Duration(minutes: 1));
        final client = SevenTvEventClient();
        service.bindSevenTvEvents(client);
        client.handleRawMessage({
          'op': 0,
          'd': {
            'type': 'entitlement.create',
            'body': {
              'object': {
                'kind': 'PAINT',
                'ref_id': 'p1',
                'user': {
                  'connections': [
                    {'platform': 'TWITCH', 'id': '111'},
                  ],
                },
              },
            },
          },
        });
        async.flushMicrotasks();
        expect(service.lookup('111')!.name, 'Known');

        clock = clock.add(const Duration(hours: 7));
        expect(service.lookup('111')!.name, 'Known');
        unawaited(service.flushForTesting());
        expect(userQueries, 2, reason: 'the old failure was not cleared');
        expect(service.lookup('111')!.name, 'Known');
        service.dispose();
        client.dispose();
      });
    });

    test('a failure response also suppresses repeat lookups', () {
      fakeAsync((async) {
        late DateTime clock;
        clock = DateTime(2026, 1, 1);
        var userQueries = 0;
        final service = SevenTvPaintService(
          gqlQuery: (query) async {
            if (query.contains('{ paints')) return null;
            userQueries++;
            return null;
          },
          now: () => clock,
        )..enabled = true;
        async.flushMicrotasks();

        service.lookup('111');
        unawaited(service.flushForTesting());
        async.flushMicrotasks();
        expect(userQueries, 1, reason: 'the first failure was not recorded');
        service.lookup('111');
        unawaited(service.flushForTesting());
        async.flushMicrotasks();
        expect(userQueries, 1, reason: 'a failed lookup retried immediately');

        clock = clock.add(const Duration(minutes: 5));
        service.lookup('111');
        expect(service.lookup('111'), isNull, reason: 'the backoff did not expire');
        unawaited(service.flushForTesting());
        async.flushMicrotasks();
        expect(userQueries, 2);
        service.dispose();
      });
    });
  });

  // Names paint from the first row of a cold start only if both the catalog
  // and the user's assignment come back from disk.
  test('a restart restores the catalog and user paints', () async {
    await CacheDb.I.reset();
    addTearDown(CacheDb.I.reset);
    final first = SevenTvPaintService(
      db: CacheDb.I,
      gqlQuery: (query) async => query.contains('{ users {')
          ? {
              'users': {
                'u0': {
                  'style': {
                    'activePaint': {'id': 'p1'},
                  },
                },
              },
            }
          : {
              'paints': {
                'paints': [_paintItem('p1', 'Known', _linearData)],
              },
            },
    )..enabled = true;
    await first.ensureCatalog();
    expect(first.lookup('111'), isNull);
    await first.flushForTesting();
    await first.saveUsersForTesting();
    first.dispose();

    final second = SevenTvPaintService(db: CacheDb.I, gqlQuery: (_) async => null)..enabled = true;
    await second.ensureCatalog();
    expect(second.lookup('111')?.name, 'Known');
    second.dispose();
  });

  group('SevenTvEventClient entitlement dispatches', () {
    test('surfaces paint and emote set entitlements with twitch ids', () async {
      final client = SevenTvEventClient();
      final events = <SevenTvEntitlementEvent>[];
      client.onEntitlement.listen(events.add);

      client.handleRawMessage({
        'op': 0,
        'd': {
          'type': 'entitlement.create',
          'body': {
            'object': {
              'kind': 'PAINT',
              'ref_id': 'paint-1',
              'user': {
                'connections': [
                  {'platform': 'TWITCH', 'id': '71092938'},
                  {'platform': 'KICK', 'id': '42'},
                ],
              },
            },
          },
        },
      });
      client.handleRawMessage({
        'op': 0,
        'd': {
          'type': 'entitlement.delete',
          'body': {
            'object': {
              'kind': 'EMOTE_SET',
              'ref_id': 'set-1',
              'user': {
                'connections': [
                  {'platform': 'TWITCH', 'id': '27237403'},
                ],
              },
            },
          },
        },
      });
      client.handleRawMessage({
        'op': 0,
        'd': {
          'type': 'entitlement.create',
          'body': {
            'object': {
              'kind': 'EMOTE_SET',
              'ref_id': 'personal-set-1',
              'user': {
                'connections': [
                  {'platform': 'TWITCH', 'id': '71092938'},
                ],
              },
            },
          },
        },
      });

      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(3));
      const cases = [
        ('PAINT', 'entitlement.create', 'paint-1', ['71092938']),
        ('EMOTE_SET', 'entitlement.delete', 'set-1', ['27237403']),
        ('EMOTE_SET', 'entitlement.create', 'personal-set-1', ['71092938']),
      ];
      for (var i = 0; i < cases.length; i++) {
        final (cosmeticKind, kind, cosmeticId, twitchIds) = cases[i];
        expect(events[i].cosmeticKind, cosmeticKind, reason: 'event $i');
        expect(events[i].kind, kind, reason: 'event $i');
        expect(events[i].cosmeticId, cosmeticId, reason: 'event $i');
        expect(events[i].twitchUserIds, twitchIds, reason: 'event $i');
      }
      client.dispose();
    });

    test('a disabled service ignores live paint entitlements', () {
      fakeAsync((async) {
        final client = SevenTvEventClient();
        final service = SevenTvPaintService(gqlQuery: (_) async => null)
          ..addPaintForTesting(const SevenTvPaint(id: 'p9', name: 'Live', layers: [], shadows: []));
        service.bindSevenTvEvents(client);
        client.handleRawMessage({
          'op': 0,
          'd': {
            'type': 'entitlement.create',
            'body': {
              'object': {
                'kind': 'PAINT',
                'ref_id': 'p9',
                'user': {
                  'connections': [
                    {'platform': 'TWITCH', 'id': '555'},
                  ],
                },
              },
            },
          },
        });
        async.flushMicrotasks();

        service.enabled = true;
        expect(service.lookup('555'), isNull, reason: 'a disabled service applied an entitlement');
        service.dispose();
        client.dispose();
      });
    });

    test('service applies live paint entitlements to lookups', () {
      fakeAsync((async) {
        final client = SevenTvEventClient();
        final service = SevenTvPaintService(gqlQuery: (_) async => null)
          ..addPaintForTesting(const SevenTvPaint(id: 'p9', name: 'Live', layers: [], shadows: []))
          ..enabled = true;
        service.bindSevenTvEvents(client);
        void send(String type) {
          client.handleRawMessage({
            'op': 0,
            'd': {
              'type': type,
              'body': {
                'object': {
                  'kind': 'PAINT',
                  'ref_id': 'p9',
                  'user': {
                    'connections': [
                      {'platform': 'TWITCH', 'id': '555'},
                    ],
                  },
                },
              },
            },
          });
          async.flushMicrotasks();
        }

        send('entitlement.create');
        expect(service.lookup('555')!.name, 'Live');

        // A chatter's message can re-send delete then create; the name must
        // not go plain in between.
        send('entitlement.delete');
        expect(service.lookup('555'), isNotNull, reason: 'blinked off');
        async.elapse(const Duration(milliseconds: 700));
        send('entitlement.create');
        async.elapse(const Duration(seconds: 5));
        expect(service.lookup('555'), isNotNull, reason: 'stale delete won');

        send('entitlement.delete');
        async.elapse(const Duration(seconds: 5));
        expect(service.lookup('555'), isNull, reason: 'a real delete lands');
        service.dispose();
        client.dispose();
      });
    });
  });

  // An animated paint holds a frame, not its cycle, so it must stop decoding
  // once no name on screen follows it.
  testWidgets('image paints stream while followed and pause after', (tester) async {
    final webp = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (_) async => webp;
    final service = SevenTvPaintService(gqlQuery: (_) async => null, images: EmoteImages())..enabled = true;
    addTearDown(() {
      EmoteUrlProvider.debugFetchOverride = null;
      service.dispose();
      PaintingBinding.instance.imageCache
        ..clearLiveImages()
        ..clear();
    });
    const paint = SevenTvPaint(
      id: 'p',
      name: 'p',
      layers: [
        SevenTvImagePaintLayer(
          images: [SevenTvPaintImage(url: 'https://paint.test/p/2x.webp', width: 128, height: 128, scale: 2)],
          opacity: 1,
        ),
      ],
      shadows: [],
    );
    final layer = paint.layers.single as SevenTvImagePaintLayer;

    Future<void> run(int ticks) async {
      for (var i = 0; i < ticks; i++) {
        await tester.pump(const Duration(milliseconds: 70));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 35)));
      }
    }

    expect(service.imageFor(layer), isNull);
    await run(10);
    expect(service.imageFor(layer), isNotNull, reason: 'first frame lands');

    var frames = 0;
    void onFrame() => frames++;
    final ticker = service.frameTicker(paint)!..addListener(onFrame);
    await run(15);
    expect(frames, greaterThan(3), reason: 'a followed paint animates');

    ticker.removeListener(onFrame);
    final paused = service.imageFor(layer);
    await run(10);
    expect(identical(service.imageFor(layer), paused), isTrue, reason: 'an unfollowed paint stops decoding');
  });

  // The wake path played every started texture, watched or not, so a paint
  // whose name scrolled away decoded forever behind whatever came next.
  testWidgets('a thaw does not resume an unfollowed paint', (tester) async {
    final webp = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (_) async => webp;
    final service = SevenTvPaintService(gqlQuery: (_) async => null, images: EmoteImages())..enabled = true;
    addTearDown(() {
      EmoteUrlProvider.debugFetchOverride = null;
      EmoteUrlProvider.applyPaintFreeze(false);
      service.dispose();
      PaintingBinding.instance.imageCache
        ..clearLiveImages()
        ..clear();
    });
    const paint = SevenTvPaint(
      id: 't',
      name: 't',
      layers: [
        SevenTvImagePaintLayer(
          images: [SevenTvPaintImage(url: 'https://paint.test/t/2x.webp', width: 128, height: 128, scale: 2)],
          opacity: 1,
        ),
      ],
      shadows: [],
    );
    final layer = paint.layers.single as SevenTvImagePaintLayer;

    Future<void> run(int ticks) async {
      for (var i = 0; i < ticks; i++) {
        await tester.pump(const Duration(milliseconds: 70));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 35)));
      }
    }

    final ticker = service.frameTicker(paint)!;
    var frames = 0;
    void onFrame() => frames++;
    ticker.addListener(onFrame);
    await run(10);
    expect(frames, greaterThan(0), reason: 'the followed paint never started');

    ticker.removeListener(onFrame);
    final paused = service.imageFor(layer);
    await run(6);
    expect(identical(service.imageFor(layer), paused), isTrue, reason: 'the unfollowed paint kept decoding');

    EmoteUrlProvider.applyPaintFreeze(true);
    await run(4);
    EmoteUrlProvider.applyPaintFreeze(false);
    await run(10);
    expect(identical(service.imageFor(layer), paused), isTrue, reason: 'the thaw resumed a paint with no follower');
  });

  // Freezing paints while idle must stop the decoder, not just hide frames.
  testWidgets('a frozen paint holds its frame and stops decoding', (tester) async {
    final webp = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (_) async => webp;
    final service = SevenTvPaintService(gqlQuery: (_) async => null, images: EmoteImages())..enabled = true;
    addTearDown(() {
      EmoteUrlProvider.debugFetchOverride = null;
      EmoteUrlProvider.applyPaintFreeze(false);
      service.dispose();
      PaintingBinding.instance.imageCache
        ..clearLiveImages()
        ..clear();
    });
    const paint = SevenTvPaint(
      id: 'f',
      name: 'f',
      layers: [
        SevenTvImagePaintLayer(
          images: [SevenTvPaintImage(url: 'https://paint.test/f/2x.webp', width: 128, height: 128, scale: 2)],
          opacity: 1,
        ),
      ],
      shadows: [],
    );
    final layer = paint.layers.single as SevenTvImagePaintLayer;

    Future<void> run(int ticks) async {
      for (var i = 0; i < ticks; i++) {
        await tester.pump(const Duration(milliseconds: 70));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 35)));
      }
    }

    final ticker = service.frameTicker(paint)!;
    void keepAlive() {}
    ticker.addListener(keepAlive);
    await run(10);
    final shown = service.imageFor(layer);
    expect(shown, isNotNull, reason: 'first frame lands');

    EmoteUrlProvider.applyPaintFreeze(true);
    await run(10);
    expect(identical(service.imageFor(layer), shown), isTrue, reason: 'a frozen paint holds its frame');

    EmoteUrlProvider.applyPaintFreeze(false);
    await run(10);
    expect(identical(service.imageFor(layer), shown), isFalse, reason: 'resuming advances the frame');
    ticker.removeListener(keepAlive);
  });

  // A texture created while frozen holds no listener until the first thaw,
  // so an eviction in between must not dispose its completer (which threw
  // "Stream has been disposed" on the next thaw and freeze instead).
  testWidgets('a paint texture evicted while frozen still thaws', (tester) async {
    final webp = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    const textureUrl = 'https://paint.test/evicted/2x.webp';
    EmoteUrlProvider.debugFetchOverride = (_) async => webp;
    final images = EmoteImages();
    final service = SevenTvPaintService(gqlQuery: (_) async => null, images: images)..enabled = true;
    addTearDown(() {
      EmoteUrlProvider.debugFetchOverride = null;
      EmoteUrlProvider.applyPaintFreeze(false);
      service.dispose();
      PaintingBinding.instance.imageCache
        ..clearLiveImages()
        ..clear();
    });
    const paint = SevenTvPaint(
      id: 'e',
      name: 'e',
      layers: [
        SevenTvImagePaintLayer(
          images: [SevenTvPaintImage(url: textureUrl, width: 128, height: 128, scale: 2)],
          opacity: 1,
        ),
      ],
      shadows: [],
    );
    final layer = paint.layers.single as SevenTvImagePaintLayer;
    final key = EmoteUrlProvider(textureUrl, images: images, exactTiming: true);

    Future<void> run(int ticks) async {
      for (var i = 0; i < ticks; i++) {
        await tester.pump(const Duration(milliseconds: 70));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 35)));
      }
    }

    EmoteUrlProvider.applyPaintFreeze(true);
    service.frameTicker(paint);

    // Wait until the first frame is cached, so the eviction below drops a
    // live completer instead of racing the load.
    for (var i = 0; i < 50; i++) {
      if (PaintingBinding.instance.imageCache.statusForKey(key).keepAlive) break;
      await tester.pump(const Duration(milliseconds: 70));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 35)));
    }
    expect(
      PaintingBinding.instance.imageCache.statusForKey(key).keepAlive,
      isTrue,
      reason: 'the paint never finished loading',
    );

    PaintingBinding.instance.imageCache.evict(key);
    await run(3);

    expect(
      () => EmoteUrlProvider.applyPaintFreeze(false),
      returnsNormally,
      reason: 'thawing an evicted paint threw Stream has been disposed',
    );
    await run(10);
    final shown = service.imageFor(layer);
    expect(shown, isNotNull, reason: 'an evicted paint resumes after thaw');

    expect(
      () => EmoteUrlProvider.applyPaintFreeze(true),
      returnsNormally,
      reason: 'refreezing an evicted paint threw Stream has been disposed',
    );
    await run(3);
    expect(identical(service.imageFor(layer), shown), isTrue, reason: 'a refrozen paint holds its frame');
  });

  testWidgets('a throttled paint never stalls for seconds', (tester) async {
    final webp = File('test/fixtures/7tv_kiss_2x.webp').readAsBytesSync();
    EmoteUrlProvider.debugFetchOverride = (_) async => webp;
    SevenTvPaintService.paintFrameRate = 15;
    final service = SevenTvPaintService(gqlQuery: (_) async => null, images: EmoteImages())..enabled = true;
    addTearDown(() {
      SevenTvPaintService.paintFrameRate = 0;
      EmoteUrlProvider.debugFetchOverride = null;
      service.dispose();
      PaintingBinding.instance.imageCache
        ..clearLiveImages()
        ..clear();
    });
    const paint = SevenTvPaint(
      id: 'p',
      name: 'p',
      layers: [
        SevenTvImagePaintLayer(
          images: [SevenTvPaintImage(url: 'https://paint.test/p/1x.webp', width: 128, height: 128, scale: 1)],
          opacity: 1,
        ),
      ],
      shadows: [],
    );
    final ticker = service.frameTicker(paint)!;
    final stamps = <DateTime>[];
    void onFrame() => stamps.add(DateTime.now());
    ticker.addListener(onFrame);
    for (var i = 0; i < 90; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 6)));
    }
    ticker.removeListener(onFrame);
    expect(stamps.length, greaterThan(5), reason: 'throttled paint still advances');
    var maxGap = Duration.zero;
    for (var i = 1; i < stamps.length; i++) {
      final gap = stamps[i].difference(stamps[i - 1]);
      if (gap > maxGap) maxGap = gap;
    }
    expect(maxGap, lessThan(const Duration(milliseconds: 500)), reason: 'a frame gap must not reach seconds');
  });
}
