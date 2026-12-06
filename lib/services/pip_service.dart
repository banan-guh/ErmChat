import 'dart:async';

import 'package:flutter/services.dart';

import '../util/log.dart';

/// Bridge over the `ermchat/pip` MethodChannel (Android system PiP, no
/// plugin). Injectable for tests: pass a fake overriding the methods below.
class PipService {
  final MethodChannel _channel;

  /// Fired when the OS PiP window opens or closes; assigning installs the
  /// channel handler, clearing both removes it.
  ValueChanged<bool>? get onPipChanged => _onPipChanged;
  ValueChanged<bool>? _onPipChanged;
  set onPipChanged(ValueChanged<bool>? value) {
    _onPipChanged = value;
    _syncHandler();
  }

  /// Fired when a PiP window action (play/pause/audio) is tapped.
  ValueChanged<String>? get onPipAction => _onPipAction;
  ValueChanged<String>? _onPipAction;
  set onPipAction(ValueChanged<String>? value) {
    _onPipAction = value;
    _syncHandler();
  }

  void _syncHandler() {
    if (_onPipChanged == null && _onPipAction == null) {
      _channel.setMethodCallHandler(null);
    } else {
      _channel.setMethodCallHandler(_onMethodCall);
    }
  }

  PipService({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('ermchat/pip');

  Future<void> _onMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'onPipChanged':
        onPipChanged?.call(call.arguments as bool? ?? false);
      case 'onPipAction':
        final action = call.arguments as String?;
        if (action != null) onPipAction?.call(action);
    }
  }

  /// Arms OS auto-enter on background (Android 12+). No-op elsewhere.
  Future<void> setAutoEnter(bool enabled) async {
    try {
      await _channel.invokeMethod('setAutoEnter', {'enabled': enabled});
    } catch (e) {
      logDebug('[Pip] set auto enter failed: $e');
    }
  }

  /// Manual entry; true when the host accepted, mode change via [onPipChanged].
  Future<bool> enterPip() async {
    try {
      return await _channel.invokeMethod<bool>('enterPip') ?? false;
    } catch (e) {
      logDebug('[Pip] enter failed: $e');
      return false;
    }
  }

  /// Refreshes the PiP action icon to match playback; no-op elsewhere.
  Future<void> updatePipActions({required bool playing}) async {
    try {
      await _channel.invokeMethod('updateActions', {'playing': playing});
    } catch (e) {
      logDebug('[Pip] update actions failed: $e');
    }
  }

  void dispose() {
    onPipChanged = null;
    onPipAction = null;
  }
}
