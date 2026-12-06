import 'package:flutter/services.dart';
import 'package:ermchat/services/pip_service.dart';

/// Test double for the `ermchat/pip` bridge: counts host entries and lets a
/// test drive [onPipChanged] the way the native host would.
class FakePipService extends PipService {
  FakePipService() : super(channel: const MethodChannel('test/pip'));

  int enterCalls = 0;

  /// Fires the host callback that opens or closes the OS PiP window.
  void triggerPipChanged(bool inPip) => onPipChanged?.call(inPip);

  @override
  Future<bool> enterPip() async {
    enterCalls++;
    return true;
  }
}
