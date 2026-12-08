import 'dart:async';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../l10n/l10n.dart';
import '../util/log.dart';

class NotificationService {
  NotificationService({AppLocalizations Function()? strings}) : _strings = strings ?? englishStrings;

  final AppLocalizations Function() _strings;
  final FlutterLocalNotificationsPlugin _plugin = FlutterLocalNotificationsPlugin();
  final _tapController = StreamController<String>.broadcast();
  String? _pendingLaunchChannel;
  bool _launchChecked = false;

  /// Last notification id; seeded from the clock once, then strictly rising.
  int _idSeq = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  Stream<String> get onNotificationTap => _tapController.stream;

  String? takePendingLaunchChannel() {
    final channel = _pendingLaunchChannel;
    _pendingLaunchChannel = null;
    return channel;
  }

  Future<void> init() async {
    const androidSettings = AndroidInitializationSettings('@mipmap/ic_launcher');
    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    const settings = InitializationSettings(android: androidSettings, iOS: iosSettings);

    await _plugin.initialize(settings: settings, onDidReceiveNotificationResponse: _onResponse);

    // Launch details stay set for the whole process; read them once.
    if (!_launchChecked) {
      _launchChecked = true;
      final details = await _plugin.getNotificationAppLaunchDetails();
      if (details?.didNotificationLaunchApp == true) {
        _pendingLaunchChannel = details?.notificationResponse?.payload;
      }
    }

    final l = _strings();
    final androidChannel = AndroidNotificationChannel(
      'chat_mentions',
      l.sectionMentions,
      description: l.notifChannelDesc,
      importance: Importance.high,
      playSound: true,
      enableVibration: true,
    );
    await _plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(androidChannel);
  }

  void _onResponse(NotificationResponse response) {
    final payload = response.payload;
    if (payload != null && payload.isNotEmpty) {
      _tapController.add(payload);
    }
  }

  static const _groupKey = 'chat_mentions_group';
  // Fixed summary ID; individual IDs are epoch seconds (no collision).
  static const _summaryId = 1;

  final _idsByChannel = <String, List<int>>{};
  final _postedIds = <int>{};
  final _summaryOrder = <int>[];
  final _summaryLineById = <int, String>{};

  // Only the last few lines render; retain a bounded window.
  static const _maxSummaryLines = 50;

  // Session total, kept apart so trimming [_summaryOrder] keeps the count.
  int _summaryTotal = 0;

  Future<void> showMentionNotification({
    required String channel,
    required String userName,
    required String message,
  }) async {
    final body = _truncate(message);
    await _post(
      channel: channel,
      title: _strings().notifPingedYou(userName, channel),
      body: body,
      payload: channel,
      summaryLine: '$userName: $body',
    );
  }

  Future<void> showWhisperNotification({required String userName, required String message}) async {
    final body = _truncate(message);
    await _post(
      channel: null,
      title: _strings().notifWhisper(userName),
      body: body,
      payload: null,
      summaryLine: _strings().notifWhisperSummary(userName, body),
    );
  }

  Future<void> _post({
    required String? channel,
    required String title,
    required String body,
    required String? payload,
    required String summaryLine,
  }) async {
    final l = _strings();
    final androidDetails = AndroidNotificationDetails(
      'chat_mentions',
      l.sectionMentions,
      channelDescription: l.notifChannelDesc,
      importance: Importance.high,
      priority: Priority.high,
      showWhen: true,
      enableVibration: true,
      playSound: true,
      groupKey: _groupKey,
    );
    const iosDetails = DarwinNotificationDetails(presentAlert: false, presentBadge: false, presentSound: false);
    final details = NotificationDetails(android: androidDetails, iOS: iosDetails);

    final id = ++_idSeq;
    _postedIds.add(id);
    if (channel != null) {
      _idsByChannel.putIfAbsent(channel, () => []).add(id);
    }
    _summaryOrder.add(id);
    _summaryLineById[id] = summaryLine;
    _summaryTotal++;
    if (_summaryOrder.length > _maxSummaryLines) {
      _summaryLineById.remove(_summaryOrder.removeAt(0));
    }

    try {
      await _plugin.show(id: id, title: title, body: body, notificationDetails: details, payload: payload);
    } on Object catch (e) {
      // iOS 27 throws when notification permission is not granted; Android
      // no-ops instead. Mentions are best-effort either way.
      logDebug('[notif] show failed: $e');
    }
    await _updateSummary();
  }

  Future<void> _updateSummary() async {
    if (_summaryOrder.isEmpty) {
      await _plugin.cancel(id: _summaryId);
      return;
    }
    final lines = [for (final id in _summaryOrder) _summaryLineById[id]!];
    final l = _strings();
    final androidDetails = AndroidNotificationDetails(
      'chat_mentions',
      l.sectionMentions,
      channelDescription: l.notifChannelDesc,
      importance: Importance.high,
      priority: Priority.high,
      groupKey: _groupKey,
      setAsGroupSummary: true,
      styleInformation: InboxStyleInformation(
        lines.length > 5 ? lines.sublist(lines.length - 5) : lines,
        contentTitle: l.notifNewMentions,
        summaryText: l.notifMentionCount(_summaryTotal),
      ),
      // Summary alerts only; children stay silent.
      playSound: false,
      enableVibration: false,
    );
    try {
      await _plugin.show(
        id: _summaryId,
        notificationDetails: NotificationDetails(android: androidDetails),
      );
    } on Object catch (e) {
      logDebug('[notif] summary show failed: $e');
    }
  }

  static String _truncate(String message) => message.length > 200 ? '${message.substring(0, 200)}...' : message;

  Future<void> clearMentionNotifications([String? channel]) async {
    if (channel == null) {
      // Session ids die with the process, so cancelAll is safe: every local notification is ours.
      _idsByChannel.clear();
      _postedIds.clear();
      _summaryOrder.clear();
      _summaryLineById.clear();
      _summaryTotal = 0;
      await _plugin.cancelAll();
      return;
    }
    final ids = List.of(_idsByChannel[channel] ?? const <int>[]);
    _idsByChannel.remove(channel);
    final removedFromSummary = <int>{};
    for (final id in ids) {
      await _plugin.cancel(id: id);
      _postedIds.remove(id);
      if (_summaryLineById.remove(id) != null) removedFromSummary.add(id);
    }
    if (removedFromSummary.isNotEmpty) {
      _summaryOrder.removeWhere(removedFromSummary.contains);
    }
    _summaryTotal -= ids.length;
    if (_summaryTotal < 0) _summaryTotal = 0;
    if (_summaryOrder.isEmpty) {
      await _plugin.cancel(id: _summaryId);
    } else if (ids.isNotEmpty) {
      await _updateSummary();
    }
  }

  void dispose() {
    _tapController.close();
  }
}
