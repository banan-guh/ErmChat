import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kProfileMode, kReleaseMode;
import 'package:flutter/services.dart' show MethodChannel;

const _channel = MethodChannel('ermchat/device');

/// Device facts for the performance screen. Channel calls fail soft so every
/// field can be shown even on platforms without the native implementation.
class DeviceInfo {
  const DeviceInfo({
    this.model,
    this.systemVersion,
    this.totalMemBytes,
    this.thermalState,
    this.lowPowerMode,
    required this.refreshRate,
    this.buildMode = kReleaseMode
        ? 'release'
        : kProfileMode
        ? 'profile'
        : 'debug',
  });

  final String? model;
  final String? systemVersion;
  final int? totalMemBytes;
  final int? thermalState;
  final bool? lowPowerMode;
  final double refreshRate;
  final String buildMode;

  static Future<T?> _fetch<T>(String method) async {
    try {
      return await _channel.invokeMethod<T>(method);
    } catch (_) {
      return null;
    }
  }

  static Future<DeviceInfo> load({required double refreshRate}) async {
    return DeviceInfo(
      model: await _fetch<String>('deviceModel'),
      systemVersion: await _fetch<String>('systemVersion'),
      totalMemBytes: await _fetch<int>('totalMemBytes'),
      thermalState: await _fetch<int>('thermalState'),
      lowPowerMode: await _fetch<bool>('lowPowerMode'),
      refreshRate: refreshRate,
    );
  }

  String get summary {
    final ram = totalMemBytes == null ? 'RAM unknown' : '${(totalMemBytes! / 1000000000).toStringAsFixed(1)} GB RAM';
    final thermal = switch (thermalState) {
      0 => 'nominal',
      1 => 'fair',
      2 => 'serious',
      3 => 'critical',
      _ => 'unknown',
    };
    final saver = switch (lowPowerMode) {
      true => 'on',
      false => 'off',
      null => 'unknown',
    };
    final os = switch (Platform.operatingSystem) {
      'ios' => 'iOS',
      'android' => 'Android',
      final other => other,
    };
    return '${model ?? 'Unknown device'} | '
        '$os ${systemVersion ?? Platform.operatingSystemVersion} | '
        '$ram | ${refreshRate.round()} Hz | thermal $thermal | '
        'battery saver $saver | $buildMode build';
  }
}
