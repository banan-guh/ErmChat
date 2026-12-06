import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ermchat/services/media_uploader.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

/// Builds a small JPEG carrying an APP1 EXIF segment with an Orientation tag
/// (6 = rotate 90 CW), spliced in right after the SOI marker.
Uint8List jpegWithExif({required int width, required int height}) {
  final base = Uint8List.fromList(
    img.encodeJpg(img.Image(width: width, height: height)),
  );
  expect(base[0], 0xFF);
  expect(base[1], 0xD8);

  const exifHeader = 'Exif\x00\x00';
  final tiff = BytesBuilder()
    ..add('II'.codeUnits) // little-endian TIFF
    ..add([0x2A, 0x00]) // magic
    ..add([0x08, 0x00, 0x00, 0x00]) // IFD0 offset
    ..add([0x01, 0x00]) // one entry
    ..add([
      0x12, 0x01, // tag 0x0112 (orientation)
      0x03, 0x00, // type SHORT
      0x01, 0x00, 0x00, 0x00, // count 1
      0x06, 0x00, 0x00, 0x00, // value 6 (rotate 90 CW)
    ])
    ..add([0x00, 0x00, 0x00, 0x00]); // no next IFD
  final payload = <int>[...exifHeader.codeUnits, ...tiff.toBytes()];
  final segmentLength = payload.length + 2;

  return Uint8List.fromList([
    ...base.take(2),
    0xFF,
    0xE1,
    segmentLength >> 8,
    segmentLength & 0xFF,
    ...payload,
    ...base.skip(2),
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('stripExif', () {
    test('removes EXIF and bakes the orientation into the pixels', () async {
      final input = jpegWithExif(width: 4, height: 2);
      expect(String.fromCharCodes(input).contains('Exif'), isTrue);

      final output = await stripExif(input);

      expect(String.fromCharCodes(output).contains('Exif'), isFalse);
      final decoded = img.decodeJpg(output)!;
      expect(decoded.width, 2);
      expect(decoded.height, 4);
    });
  });

  Future<File> tempUploadFile() async {
    final dir = await Directory.systemTemp.createTemp('ermchat_upload_test');
    final file = File('${dir.path}/image.png');
    await file.writeAsBytes([0x89, 0x50, 0x4E, 0x47]);
    return file;
  }

  group('UploaderConfig', () {
    test('parses semicolon-separated headers', () {
      const config = UploaderConfig(
        uploadUrl: 'https://example.com/upload',
        formField: 'file',
        headers: 'X-A: 1; X-B:two; garbage; X-C: three ',
      );
      expect(config.parsedHeaders, [
        (name: 'X-A', value: '1'),
        (name: 'X-B', value: 'two'),
        (name: 'X-C', value: 'three'),
      ]);
    });

    test('round-trips through json, defaulting missing fields', () {
      const config = UploaderConfig(
        uploadUrl: 'https://example.com/upload',
        formField: 'file',
        headers: 'X-A: 1',
        imageLinkPattern: '{link}',
        deletionLinkPattern: '{delete}',
      );
      final back = UploaderConfig.fromJson(config.toJson());
      expect(back.uploadUrl, config.uploadUrl);
      expect(back.deletionLinkPattern, '{delete}');

      final empty = UploaderConfig.fromJson(const {});
      expect(empty.uploadUrl, UploaderConfig.defaultConfig.uploadUrl);
      expect(empty.formField, UploaderConfig.defaultConfig.formField);
    });

    test('presets resolve their id and round-trip through json', () {
      expect(UploaderConfig.defaultConfig.presetId, 'kappalol');
      expect(uploaderPresets.length, greaterThan(3));

      for (final preset in uploaderPresets) {
        expect(preset.config.presetId, preset.id);
        expect(
          UploaderConfig.fromJson(preset.config.toJson()),
          preset.config,
          reason: '${preset.id} must survive a save and reload as itself',
        );
      }

      expect(
        const UploaderConfig(
          uploadUrl: 'https://example.com/upload',
          formField: 'file',
        ).presetId,
        isNull,
        reason: 'an unknown endpoint is a custom setup',
      );
    });

    test('parses extra form field pairs like headers', () {
      const config = UploaderConfig(
        uploadUrl: 'https://example.com/upload',
        formField: 'fileToUpload',
        extraFields: 'reqtype: fileupload; time: 24h; broken',
      );
      expect(config.parsedExtraFields, [
        (name: 'reqtype', value: 'fileupload'),
        (name: 'time', value: '24h'),
      ]);
    });
  });

  group('MediaUploader.uploadMedia', () {
    // Shipped bug: a fixed 10s cap failed every photo a slow connection
    // took longer than that to send.
    test('a slow upload finishes; a stalled one times out', () {
      fakeAsync((async) {
        final bytes = Uint8List(300 * 1024);
        final progress = <double>[];
        UploadResult? result;
        MediaUploader(client: _PacedClient(const Duration(seconds: 5)))
            .uploadBytes(
              bytes,
              filename: 'big.png',
              mimeType: 'image/png',
              onProgress: progress.add,
            )
            .then((r) => result = r);
        async.elapse(const Duration(minutes: 1));
        expect(
          result?.imageLink,
          'https://kappa.lol/ok',
          reason: 'about 25s of steady chunks outlasts the old 10s cap',
        );
        expect(progress.length, greaterThan(4));
        for (var i = 1; i < progress.length; i++) {
          expect(progress[i], greaterThan(progress[i - 1]));
        }
        expect(progress.last, 1.0);

        Object? error;
        MediaUploader(client: _PacedClient(const Duration(seconds: 31)))
            .uploadBytes(bytes, filename: 'big.png', mimeType: 'image/png')
            .catchError((Object e) {
              error = e;
              return const UploadResult(imageLink: '');
            });
        async.elapse(const Duration(seconds: 40));
        expect(error, isA<TimeoutException>());
      });
    });

    test('parses {link} pattern from kappalol.com response', () async {
      final uploader = MediaUploader(
        client: MockClient((request) async {
          expect(request.url.toString(), 'https://kappalol.com/api/upload');
          expect(request.headers['User-Agent'], 'ermchat');
          return http.Response(
            '{"id":"abc","link":"https://kappalol.com/abc","delete":"https://kappalol.com/delete?key"}',
            200,
          );
        }),
      );
      final file = await tempUploadFile();

      final result = await uploader.uploadMedia(file);

      expect(result.imageLink, 'https://kappalol.com/abc');
      expect(result.deleteLink, 'https://kappalol.com/delete?key');
    });

    test('substitutes nested pattern tokens', () async {
      final uploader = MediaUploader(
        client: MockClient(
          (_) async => http.Response('{"id":"abc","ext":".png"}', 200),
        ),
      );
      await uploader.saveConfig(
        const UploaderConfig(
          uploadUrl: 'https://example.com/upload',
          formField: 'file',
          imageLinkPattern: 'https://example.com/{id}{ext}',
          deletionLinkPattern: '{delete}',
        ),
      );
      final file = await tempUploadFile();

      final result = await uploader.uploadMedia(file);

      expect(result.imageLink, 'https://example.com/abc.png');
      expect(result.deleteLink, isNull);
    });

    test('uses raw body when no image link pattern is set', () async {
      final uploader = MediaUploader(
        client: MockClient(
          (_) async => http.Response('https://kappa.lol/raw', 200),
        ),
      );
      await uploader.saveConfig(
        const UploaderConfig(
          uploadUrl: 'https://example.com/upload',
          formField: 'file',
          imageLinkPattern: null,
        ),
      );
      final file = await tempUploadFile();

      final result = await uploader.uploadMedia(file);

      expect(result.imageLink, 'https://kappa.lol/raw');
      expect(result.deleteLink, isNull);
    });

    test('throws on non-2xx responses', () async {
      final uploader = MediaUploader(
        client: MockClient((_) async => http.Response('oops', 500)),
      );
      final file = await tempUploadFile();

      expect(uploader.uploadMedia(file), throwsA(isA<HttpException>()));
    });

    test('sends preset extra form fields alongside the file', () async {
      final uploader = MediaUploader(
        client: MockClient((request) async {
          // Multipart carries binary file bytes, so decode as latin1.
          final body = latin1.decode(request.bodyBytes);
          expect(body, contains('name="reqtype"'));
          expect(body, contains('fileupload'));
          expect(body, contains('name="time"'));
          expect(body, contains('24h'));
          return http.Response('https://litterbox.catbox.moe/abc.png', 200);
        }),
      );
      await uploader.saveConfig(
        uploaderPresets.firstWhere((p) => p.id == 'litterbox').config,
      );
      final file = await tempUploadFile();

      final result = await uploader.uploadMedia(file);

      expect(result.imageLink, 'https://litterbox.catbox.moe/abc.png');
    });

    test('host presets match their documented responses', () async {
      final cases = <(String, String, String, String)>[
        (
          'kappalol',
          '{"link":"https://kappalol.com/abc"}',
          'https://kappalol.com/abc',
          'file',
        ),
        (
          'kappa',
          '{"link":"https://kappa.lol/abc"}',
          'https://kappa.lol/abc',
          'file',
        ),
        (
          'femboy',
          '{"link":"https://femboy.beauty/abc"}',
          'https://femboy.beauty/abc',
          'file',
        ),
        (
          'segs',
          '{"link":"https://segs.lol/abc"}',
          'https://segs.lol/abc',
          'file',
        ),
        (
          'gachi',
          '{"link":"https://gachi.gay/abc"}',
          'https://gachi.gay/abc',
          'file',
        ),
        (
          'nuuls',
          'https://i.nuuls.com/abc',
          'https://i.nuuls.com/abc',
          'attachment',
        ),
        (
          'olrite',
          '{"success":true,"url":"https://olrite.lol/abc"}',
          'https://olrite.lol/abc',
          'file',
        ),
      ];
      for (final (id, body, expected, field) in cases) {
        final config = uploaderPresets.firstWhere((p) => p.id == id).config;
        final uploader = MediaUploader(
          client: MockClient((request) async {
            expect(
              latin1.decode(request.bodyBytes),
              contains('name="$field"'),
              reason: '$id sends the wrong multipart field',
            );
            return http.Response(body, 200);
          }),
        );
        await uploader.saveConfig(config);
        final file = await tempUploadFile();

        final result = await uploader.uploadMedia(file);

        expect(
          result.imageLink,
          expected,
          reason: '$id misparses its response',
        );
      }
    });
  });

  group('MediaUploader recent uploads', () {
    test('addRecent keeps every entry so delete links survive', () async {
      final uploader = MediaUploader(
        client: MockClient((_) async => http.Response('', 200)),
      );
      for (var i = 0; i < 60; i++) {
        await uploader.addRecent(
          UploadResult(imageLink: 'https://kappa.lol/$i', deleteLink: null),
        );
      }

      final uploads = await uploader.recentUploads();
      expect(uploads.length, 60);
      expect(uploads.first.imageLink, 'https://kappa.lol/59');
      expect(uploads.last.imageLink, 'https://kappa.lol/0');
    });
  });
}

/// Takes one body chunk per [gap] of fake time, as a slow connection would,
/// and aborts like IOClient when the request asks it to.
class _PacedClient extends http.BaseClient {
  _PacedClient(this.gap);

  final Duration gap;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final abort = request is http.Abortable ? request.abortTrigger : null;
    var aborted = false;
    abort?.whenComplete(() => aborted = true);
    await for (final _ in request.finalize()) {
      await Future<void>.delayed(gap);
      if (aborted) throw http.RequestAbortedException(request.url);
    }
    return http.StreamedResponse(
      Stream.value('{"link":"https://kappa.lol/ok"}'.codeUnits),
      200,
    );
  }
}
