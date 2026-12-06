import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../util/log.dart';

/// Restarts the app so settings that are read once at launch take effect.
abstract final class AppRestart {
  static const _channel = MethodChannel('ermchat/app');

  /// Only Android restarts the activity itself. Other platforms ask the user
  /// to close and reopen the app instead.
  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<void> restart() async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>('restart');
    } on PlatformException catch (e) {
      logDebug('[Restart] failed: $e');
    } on MissingPluginException catch (e) {
      logDebug('[Restart] missing: $e');
    }
  }
}
