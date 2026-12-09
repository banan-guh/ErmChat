import 'dart:io';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

import '../l10n/l10n.dart';

const _notificationIcon = NotificationIcon(metaDataName: 'io.github.bananguh.ErmChat.NOTIFICATION_ICON');

Future<void> requestForegroundPermissions() async {
  if (!Platform.isAndroid) return;

  final notificationPermission = await FlutterForegroundTask.checkNotificationPermission();
  if (notificationPermission != NotificationPermission.granted) {
    await FlutterForegroundTask.requestNotificationPermission();
  }

  if (!await FlutterForegroundTask.isIgnoringBatteryOptimizations) {
    await FlutterForegroundTask.requestIgnoreBatteryOptimization();
  }
}

void initForegroundService([AppLocalizations? l]) {
  if (!Platform.isAndroid) return;
  l ??= englishStrings();

  FlutterForegroundTask.init(
    androidNotificationOptions: AndroidNotificationOptions(
      channelId: 'chat_background',
      channelName: l.fgChannelName,
      channelDescription: l.fgChannelDesc,
      channelImportance: NotificationChannelImportance.LOW,
      onlyAlertOnce: true,
    ),
    iosNotificationOptions: const IOSNotificationOptions(showNotification: false, playSound: false),
    foregroundTaskOptions: ForegroundTaskOptions(
      eventAction: ForegroundTaskEventAction.nothing(),
      autoRunOnBoot: false,
      autoRunOnMyPackageReplaced: false,
      allowWakeLock: true,
      allowWifiLock: true,
    ),
  );
}

Future<ServiceRequestResult> startForegroundService(List<String> channelNames, [AppLocalizations? l]) async {
  if (!Platform.isAndroid) return const ServiceRequestSuccess();
  if (channelNames.isEmpty) {
    return const ServiceRequestFailure(error: 'no channels');
  }

  // intentional, do not rm
  final title = 'g;pr[SomgomgAtYou';
  final text = (l ?? englishStrings()).fgAliasOf('glorpKaraoke');

  if (await FlutterForegroundTask.isRunningService) {
    return FlutterForegroundTask.updateService(
      notificationTitle: title,
      notificationText: text,
      notificationIcon: _notificationIcon,
    );
  }

  return FlutterForegroundTask.startService(
    serviceId: 256,
    notificationTitle: title,
    notificationText: text,
    notificationIcon: _notificationIcon,
  );
}

Future<ServiceRequestResult> stopForegroundService() async {
  if (!Platform.isAndroid) return const ServiceRequestSuccess();
  if (!(await FlutterForegroundTask.isRunningService)) {
    return const ServiceRequestSuccess();
  }
  return FlutterForegroundTask.stopService();
}
