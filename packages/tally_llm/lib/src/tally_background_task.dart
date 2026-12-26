import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Platform bridge for requesting bounded OS background execution time on iOS
/// (`UIApplication.beginBackgroundTask`) so the 15-second grace unload timer
/// can reliably release Metal/model buffers before iOS suspends the process.
abstract interface class TallyBackgroundTaskBridge {
  /// Requests OS background execution time.
  ///
  /// Returns `true` if background execution time was granted (or is not
  /// restricted on the current platform). Returns `false` if the OS denied
  /// background execution so the caller should unload immediately.
  ///
  /// When [onExpired] fires, the OS is about to suspend the process and the
  /// caller must unload immediately.
  Future<bool> beginBackgroundTask({required VoidCallback onExpired});

  /// Releases any active OS background task assertion.
  Future<void> endBackgroundTask();
}

/// Default [MethodChannel]-backed iOS background task bridge.
class MethodChannelTallyBackgroundTaskBridge
    implements TallyBackgroundTaskBridge {
  MethodChannelTallyBackgroundTaskBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'com.zhangaccounting.tally_llm/background';

  final MethodChannel _channel;
  VoidCallback? _onExpired;
  bool _handlerInstalled = false;

  void _ensureHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((MethodCall call) async {
      if (call.method == 'onBackgroundTaskExpired') {
        final cb = _onExpired;
        _onExpired = null;
        cb?.call();
      }
    });
  }

  @override
  Future<bool> beginBackgroundTask({required VoidCallback onExpired}) async {
    if (kIsWeb || !Platform.isIOS) {
      return true;
    }
    _ensureHandler();
    _onExpired = onExpired;
    try {
      final granted = await _channel.invokeMethod<bool>('beginBackgroundTask');
      if (granted != true) {
        _onExpired = null;
        return false;
      }
      return true;
    } on MissingPluginException {
      _onExpired = null;
      return false;
    } on PlatformException {
      _onExpired = null;
      return false;
    }
  }

  @override
  Future<void> endBackgroundTask() async {
    _onExpired = null;
    if (kIsWeb || !Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>('endBackgroundTask');
    } on MissingPluginException {
      // Ignore in unit tests or platforms without the iOS plugin channel.
    } on PlatformException {
      // Ignore best-effort cleanup failure.
    }
  }
}
