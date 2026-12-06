import 'dart:async';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:ermchat/widgets/badge_image.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;

void main() {
  late DateTime t;
  late BadgeLoadBackoff backoff;

  setUp(() {
    t = DateTime(2026, 1, 1);
    backoff = BadgeLoadBackoff();
  });

  test('a permanent failure expires after its long delay', () {
    withClock(Clock(() => t), () {
      backoff.record('gone', permanent: true);
      expect(backoff.isBlocked('gone'), isTrue);
      expect(backoff.isBlocked('other'), isFalse);

      t = t.add(BadgeLoadBackoff.permanentDelay - const Duration(seconds: 1));
      expect(backoff.isBlocked('gone'), isTrue);
      t = t.add(const Duration(seconds: 1));
      expect(backoff.isBlocked('gone'), isFalse);
    });
  });

  test('a transient failure doubles up to the cap', () {
    withClock(Clock(() => t), () {
      backoff.record('flaky', permanent: false);
      t = t.add(BadgeLoadBackoff.transientBase);
      expect(
        backoff.isBlocked('flaky'),
        isFalse,
        reason: 'the first transient failure waits only the base delay',
      );

      backoff.record('flaky', permanent: false);
      t = t.add(BadgeLoadBackoff.transientBase);
      expect(
        backoff.isBlocked('flaky'),
        isTrue,
        reason: 'the second consecutive failure doubles the delay',
      );

      for (var i = 0; i < 10; i++) {
        backoff.record('flaky', permanent: false);
      }
      t = t.add(BadgeLoadBackoff.transientCap);
      expect(
        backoff.isBlocked('flaky'),
        isFalse,
        reason: 'the transient delay never exceeds the cap',
      );
    });
  });

  test('a good load forgets the failure and its strikes', () {
    withClock(Clock(() => t), () {
      backoff.record('url', permanent: true);
      backoff.forget('url');
      expect(backoff.isBlocked('url'), isFalse);

      backoff.record('url', permanent: false);
      t = t.add(BadgeLoadBackoff.transientBase);
      expect(
        backoff.isBlocked('url'),
        isFalse,
        reason: 'the strike count starts over after a good load',
      );
    });
  });

  test('the map keeps the newest records', () {
    withClock(Clock(() => t), () {
      for (var i = 0; i < BadgeLoadBackoff.maxEntries + 5; i++) {
        backoff.record('u$i', permanent: true);
      }
      expect(
        backoff.isBlocked('u0'),
        isFalse,
        reason: 'the oldest records drop once the map is full',
      );
      expect(backoff.isBlocked('u${BadgeLoadBackoff.maxEntries + 4}'), isTrue);
    });
  });

  test('gone URLs and undecodable bytes are permanent', () {
    expect(
      BadgeLoadBackoff.isPermanent(const HttpExceptionWithStatus(404, '')),
      isTrue,
    );
    expect(
      BadgeLoadBackoff.isPermanent(const HttpExceptionWithStatus(410, '')),
      isTrue,
    );
    expect(
      BadgeLoadBackoff.isPermanent(const HttpExceptionWithStatus(403, '')),
      isTrue,
    );
    expect(
      BadgeLoadBackoff.isPermanent(Exception('Invalid image data')),
      isTrue,
    );
    expect(
      BadgeLoadBackoff.isPermanent(const HttpExceptionWithStatus(503, '')),
      isFalse,
    );
    expect(BadgeLoadBackoff.isPermanent(TimeoutException('slow')), isFalse);
    expect(BadgeLoadBackoff.isPermanent(ClientException('offline')), isFalse);
    expect(BadgeLoadBackoff.isPermanent(SocketException('offline')), isFalse);
    expect(
      BadgeLoadBackoff.isPermanent(const HandshakeException('bad tls')),
      isFalse,
    );
  });
}
