import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Result of requesting bounded OS background execution time.
@immutable
class TallyBackgroundTaskGrant {
  const TallyBackgroundTaskGrant({
    required this.granted,
    required this.token,
    this.remainingTime,
  });

  final bool granted;
  final int token;

  /// Bounded OS-reported remaining background execution time, or `null` when
  /// unbounded/unavailable on the current platform.
  final Duration? remainingTime;
}

/// Platform bridge for requesting bounded OS background execution time on iOS
/// (`UIApplication.beginBackgroundTask`) so the 15-second grace unload timer
/// can reliably release Metal/model buffers before iOS suspends the process.
///
/// Every [beginBackgroundTask], expiration callback, and [endBackgroundTask]
/// carries an explicit [token] so a delayed reply or teardown from an older
/// background cycle can never terminate or clear a newer cycle's task.
abstract interface class TallyBackgroundTaskBridge {
  /// Requests OS background execution time tagged with [token].
  ///
  /// When [onExpired] fires with `expiredToken`, the OS is about to suspend
  /// the process and the caller must unload immediately if `expiredToken`
  /// matches the active background cycle.
  Future<TallyBackgroundTaskGrant> beginBackgroundTask({
    required int token,
    required void Function(int expiredToken) onExpired,
  });

  /// Releases the OS background task assertion matching [token].
  Future<void> endBackgroundTask(int token);
}

/// Default [MethodChannel]-backed iOS background task bridge.
class MethodChannelTallyBackgroundTaskBridge
    implements TallyBackgroundTaskBridge {
  MethodChannelTallyBackgroundTaskBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'com.zhangaccounting.tally_llm/background';

  final MethodChannel _channel;
  final Map<int, void Function(int)> _expiryCallbacks = {};
  bool _handlerInstalled = false;

  void _ensureHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((MethodCall call) async {
      if (call.method == 'onBackgroundTaskExpired') {
        final expiredToken = call.arguments as int?;
        if (expiredToken != null) {
          final cb = _expiryCallbacks.remove(expiredToken);
          cb?.call(expiredToken);
        }
      }
    });
  }

  @override
  Future<TallyBackgroundTaskGrant> beginBackgroundTask({
    required int token,
    required void Function(int expiredToken) onExpired,
  }) async {
    if (kIsWeb || !Platform.isIOS) {
      return TallyBackgroundTaskGrant(granted: true, token: token);
    }
    _ensureHandler();
    _expiryCallbacks[token] = onExpired;
    try {
      final raw = await _channel.invokeMethod<Object?>('beginBackgroundTask', {
        'token': token,
      });
      if (raw is Map<Object?, Object?>) {
        final granted = raw['granted'] == true;
        final remainingSec = raw['remainingSeconds'];
        final remainingTime = (remainingSec is num && remainingSec >= 0)
            ? Duration(milliseconds: (remainingSec * 1000).round())
            : null;
        if (!granted) {
          _expiryCallbacks.remove(token);
        }
        return TallyBackgroundTaskGrant(
          granted: granted,
          token: token,
          remainingTime: remainingTime,
        );
      }
      if (raw is bool) {
        if (!raw) _expiryCallbacks.remove(token);
        return TallyBackgroundTaskGrant(granted: raw, token: token);
      }
      _expiryCallbacks.remove(token);
      return TallyBackgroundTaskGrant(granted: false, token: token);
    } on MissingPluginException {
      _expiryCallbacks.remove(token);
      return TallyBackgroundTaskGrant(granted: false, token: token);
    } on PlatformException {
      _expiryCallbacks.remove(token);
      return TallyBackgroundTaskGrant(granted: false, token: token);
    }
  }

  @override
  Future<void> endBackgroundTask(int token) async {
    _expiryCallbacks.remove(token);
    if (kIsWeb || !Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>('endBackgroundTask', {'token': token});
    } on MissingPluginException {
      // Ignore in unit tests or platforms without the iOS plugin channel.
    } on PlatformException {
      // Ignore best-effort cleanup failure.
    }
  }
}
