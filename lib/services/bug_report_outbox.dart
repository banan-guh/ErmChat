import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../l10n/l10n.dart';
import '../models/bug_report.dart';
import '../util/log.dart';

/// Local store and send queue for in-app bug reports.
///
/// Drafts and queued reports persist to one JSON file, so nothing is lost
/// offline or across restarts. [flush] sends queued reports one at a time;
/// each carries its stable id, so a resend after a lost response returns
/// the first result instead of opening a second issue.
class BugReportOutbox extends ChangeNotifier {
  BugReportOutbox({
    required this.endpoint,
    required this.accessToken,
    this.fallbackEndpoint = '',
    this.secret = '',
    http.Client? client,
    Directory? directory,
    AppLocalizations Function()? strings,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now,
       _strings = strings ?? englishStrings,
       _client = client ?? http.Client(),
       _ownsClient = client == null,
       _dir = directory;

  /// ermchatbot `POST /report` URL. Empty disables sending.
  final String endpoint;

  /// Second host tried when the primary is unreachable or 5xx. Empty
  /// disables the fallback.
  final String fallbackEndpoint;
  final String secret;

  /// Current Twitch user token; null while signed out.
  final String? Function() accessToken;

  final DateTime Function() _now;
  final AppLocalizations Function() _strings;
  final http.Client _client;
  final bool _ownsClient;
  Directory? _dir;

  /// Newest first.
  final List<BugReport> _reports = [];
  bool _loaded = false;
  bool _flushing = false;
  bool _disposed = false;
  Timer? _retryTimer;
  DateTime? _statusCheckedAt;

  /// Covers a free-tier server waking from sleep (about a minute).
  static const sendTimeout = Duration(seconds: 90);

  /// Sent reports kept for the history list.
  static const maxSentKept = 50;

  /// Minimum gap between status checks of sent reports.
  static const statusInterval = Duration(minutes: 5);

  List<BugReport> get reports => List.unmodifiable(_reports);

  BugReport? byId(String id) {
    for (final r in _reports) {
      if (r.id == id) return r;
    }
    return null;
  }

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final file = await _file();
      if (file == null || !await file.exists()) return;
      final list = jsonDecode(await file.readAsString());
      if (list is! List) return;
      for (final item in list) {
        if (item is! Map) continue;
        // One mistyped entry must not drop the reports after it.
        try {
          final r = BugReport.fromJson(Map<String, dynamic>.from(item));
          if (r != null) _reports.add(r);
        } catch (e) {
          logDebug('[BugReportOutbox] skipped a corrupt report: $e');
        }
      }
      _notify();
    } catch (e) {
      // A corrupt file must not block the app; the outbox starts empty.
      logDebug('[BugReportOutbox] load failed: $e');
    }
  }

  /// A fresh draft with pre-filled [diagnostics]. Not stored until saved.
  BugReport newDraft({String diagnostics = ''}) =>
      BugReport(id: _uuidV4(), createdAt: _now(), diagnostics: diagnostics);

  /// Stores [report] as a draft (insert or replace).
  Future<void> saveDraft(BugReport report) async {
    report.status = BugReportStatus.draft;
    _upsert(report);
    await _persist();
  }

  Future<void> delete(String id) async {
    _reports.removeWhere((r) => r.id == id);
    _notify();
    await _persist();
  }

  /// Queues [report] and tries to send it now.
  Future<void> submit(BugReport report) async {
    report
      ..status = BugReportStatus.queued
      ..lastError = null
      ..attempts = 0;
    _upsert(report);
    await _persist();
    await flush();
  }

  /// Sends every queued report, up to [_flushParallelism] at a time. Safe
  /// to call often (app start, network back, sign-in): overlapping calls
  /// collapse into the running pass. A retryable failure stops new chunks:
  /// the server or network is down, so later reports would fail too. Each
  /// flush sends every queued report at most once; a report that stays
  /// queued (an expired sign-in) waits for the next flush.
  Future<void> flush() async {
    if (_flushing || _disposed || endpoint.isEmpty) return;
    _flushing = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    Duration? retryIn;
    try {
      final queued = [
        for (final r in _reports.reversed)
          if (r.status == BugReportStatus.queued) r,
      ];
      if (queued.isNotEmpty) {
        final token = accessToken();
        if (token == null) {
          for (final r in queued) {
            r.lastError = _strings().outboxSignInToSend;
          }
        } else {
          for (var i = 0; i < queued.length; i += _flushParallelism) {
            if (_disposed) break;
            final chunk = queued.skip(i).take(_flushParallelism).toList();
            final waits = await Future.wait([
              for (final r in chunk) _send(r, token),
            ]);
            await _persist();
            for (final wait in waits) {
              if (wait != null) {
                retryIn = wait;
                break;
              }
            }
            if (retryIn != null) break;
          }
        }
      }
    } finally {
      _flushing = false;
      _notify();
    }
    if (retryIn != null && !_disposed) {
      _retryTimer = Timer(retryIn, () => unawaited(flush()));
    }
  }

  /// How many reports one flush chunk sends at once.
  static const _flushParallelism = 3;

  /// Updates sent reports with their issue's status and reply count, at
  /// most once per [statusInterval]. Reports whose issue was deleted leave
  /// the list. Failures are silent; the next call tries again.
  Future<void> refreshStatus() async {
    final now = _now();
    final last = _statusCheckedAt;
    if (_disposed || endpoint.isEmpty) return;
    if (last != null && now.difference(last) < statusInterval) return;
    final token = accessToken();
    final sent = {
      for (final r in _reports)
        if (r.status == BugReportStatus.sent) r.id: r,
    };
    if (token == null || sent.isEmpty) return;
    _statusCheckedAt = now;
    final resp = await _postReport(
      '/status',
      token,
      jsonEncode({'ids': sent.keys.toList()}),
    );
    if (resp == null || resp.statusCode != 200) return;
    final List<dynamic> states;
    try {
      states = _decode(resp.body)['reports'] as List<dynamic>? ?? const [];
    } catch (e) {
      logDebug('[BugReportOutbox] status check failed: $e');
      return;
    }
    if (_disposed) return;
    for (final s in states.whereType<Map<String, dynamic>>()) {
      final r = sent[s['id']];
      if (r == null) continue;
      if (s['gone'] == true) {
        _reports.remove(r);
        continue;
      }
      r
        ..issueStatus = s['status'] as String? ?? r.issueStatus
        ..replies = s['replies'] as int? ?? r.replies;
    }
    _notify();
    await _persist();
  }

  /// Marks a sent report's replies as read.
  Future<void> markSeen(String id) async {
    final r = byId(id);
    if (r == null || !r.hasNewReplies) return;
    r.seenReplies = r.replies;
    _notify();
    await _persist();
  }

  /// Sends one report and records the outcome on it. Returns how long to
  /// wait before retrying, or null when the report reached a final state
  /// (or needs the user, like an expired sign-in).
  Future<Duration?> _send(BugReport r, String token) async {
    final resp = await _postReport(
      '',
      token,
      jsonEncode({
        'id': r.id,
        'title': r.title,
        'kind': r.kind.name,
        'body': r.buildBody(),
      }),
    );
    if (resp == null) {
      // Both hosts unreachable or 5xx: the queue retries.
      return _retryable(r, _strings().outboxWaitingConnection);
    }
    final code = resp.statusCode;
    if (code == 200) {
      final json = _decode(resp.body);
      r
        ..status = BugReportStatus.sent
        ..issueNumber = json['issue'] as int?
        ..issueUrl = json['url'] as String?
        ..lastError = null
        ..attempts = 0;
      _trimSent();
      return null;
    }
    final message = _decode(resp.body)['error'] as String?;
    if (code == 401) {
      // Stays queued; the next sign-in (auth change) flushes again.
      r.lastError = _strings().outboxSignInExpired;
      return null;
    }
    if (code == 429) {
      r.lastError = _strings().outboxDailyLimit;
      final after = int.tryParse(resp.headers['retry-after'] ?? '');
      return Duration(seconds: after ?? 3600);
    }
    if (code >= 400 && code < 500) {
      r
        ..status = BugReportStatus.failed
        ..lastError = message ?? _strings().outboxRejected(code);
      return null;
    }
    return _retryable(r, _strings().outboxServerUnavailable);
  }

  /// Posts [body] to the primary report host, falling back to the second
  /// host when the primary is unreachable or answers 5xx. [suffix] appends
  /// to both URLs (e.g. `/status`). Null when neither host answered
  /// usefully. Each attempt keeps the 90s send timeout.
  Future<http.Response?> _postReport(
    String suffix,
    String token,
    String body,
  ) async {
    var resp = await _postOnce('$endpoint$suffix', token, body);
    if ((resp == null || resp.statusCode >= 500) &&
        fallbackEndpoint.isNotEmpty) {
      final second = await _postOnce('$fallbackEndpoint$suffix', token, body);
      if (second != null) resp = second;
    }
    return resp;
  }

  /// One report POST; null on transport failure or timeout.
  Future<http.Response?> _postOnce(
    String url,
    String token,
    String body,
  ) async {
    try {
      return await _client
          .post(
            Uri.parse(url),
            headers: {
              'Authorization': 'Bearer $token',
              'Content-Type': 'application/json',
              if (secret.isNotEmpty) 'X-Report-Secret': secret,
            },
            body: body,
          )
          .timeout(sendTimeout);
    } catch (_) {
      return null;
    }
  }

  /// Backoff for transient failures: 1, 2, 4 ... minutes, capped at an hour.
  Duration _retryable(BugReport r, String message) {
    r
      ..lastError = message
      ..attempts += 1;
    final minutes = min(60, 1 << min(r.attempts - 1, 6));
    return Duration(minutes: minutes);
  }

  static Map<String, dynamic> _decode(String body) {
    try {
      final json = jsonDecode(body);
      return json is Map<String, dynamic> ? json : const {};
    } catch (_) {
      // A non-JSON reply has no fields.
      return const {};
    }
  }

  void _trimSent() {
    var kept = 0;
    _reports.removeWhere(
      (r) => r.status == BugReportStatus.sent && ++kept > maxSentKept,
    );
  }

  void _upsert(BugReport report) {
    final i = _reports.indexWhere((r) => r.id == report.id);
    if (i >= 0) {
      _reports[i] = report;
    } else {
      _reports.insert(0, report);
    }
    _notify();
  }

  Future<File?> _file() async {
    try {
      _dir ??= await getApplicationDocumentsDirectory();
    } catch (_) {
      // No documents directory: the outbox stays in memory.
      return null;
    }
    return File('${_dir!.path}${Platform.pathSeparator}bug_reports.json');
  }

  // Saves run one after another: two at once would share the temp file and
  // could rename a half-written one into place.
  Future<void> _persistQueue = Future.value();

  Future<void> _persist() =>
      _persistQueue = _persistQueue.then((_) => _write());

  Future<void> _write() async {
    try {
      final file = await _file();
      if (file == null) return;
      final json = jsonEncode([for (final r in _reports) r.toJson()]);
      // Write-then-rename so a kill mid-write cannot corrupt the outbox.
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(json, flush: true);
      await tmp.rename(file.path);
    } catch (e) {
      logDebug('[BugReportOutbox] persist failed: $e');
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  static String _uuidV4() {
    final rnd = Random.secure();
    final b = List<int>.generate(16, (_) => rnd.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final hex = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  @override
  void dispose() {
    _disposed = true;
    _retryTimer?.cancel();
    if (_ownsClient) _client.close();
    super.dispose();
  }
}
