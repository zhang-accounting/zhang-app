import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

int _globalNextBackgroundTaskToken = 0;

/// Allocates a process-wide monotonically increasing background task token so
/// recreating controllers or bridge instances can never reuse a token that may
/// still have a delayed native reply or expiration event in flight.
int allocateTallyBackgroundTaskToken() => ++_globalNextBackgroundTaskToken;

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
///
/// Shares a single per-channel expiration router across all instances targeting
/// the same [MethodChannel.name] so creating a new controller/bridge never
/// overwrites `setMethodCallHandler` or drops another instance's active token
/// callback.
class MethodChannelTallyBackgroundTaskBridge
    implements TallyBackgroundTaskBridge {
  MethodChannelTallyBackgroundTaskBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'com.zhangaccounting.tally_llm/background';

  static final Map<String, _SharedBackgroundChannelRouter> _routers = {};

  final MethodChannel _channel;

  _SharedBackgroundChannelRouter _router() => _routers.putIfAbsent(
    _channel.name,
    () => _SharedBackgroundChannelRouter(_channel),
  );

  @override
  Future<TallyBackgroundTaskGrant> beginBackgroundTask({
    required int token,
    required void Function(int expiredToken) onExpired,
  }) async {
    if (kIsWeb || !Platform.isIOS) {
      return TallyBackgroundTaskGrant(granted: true, token: token);
    }
    final router = _router();
    router.registerExpiry(token, onExpired);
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
          router.removeExpiry(token);
        }
        return TallyBackgroundTaskGrant(
          granted: granted,
          token: token,
          remainingTime: remainingTime,
        );
      }
      if (raw is bool) {
        if (!raw) router.removeExpiry(token);
        return TallyBackgroundTaskGrant(granted: raw, token: token);
      }
      router.removeExpiry(token);
      return TallyBackgroundTaskGrant(granted: false, token: token);
    } on MissingPluginException {
      router.removeExpiry(token);
      return TallyBackgroundTaskGrant(granted: false, token: token);
    } on PlatformException {
      router.removeExpiry(token);
      return TallyBackgroundTaskGrant(granted: false, token: token);
    }
  }

  @override
  Future<void> endBackgroundTask(int token) async {
    _routers[_channel.name]?.removeExpiry(token);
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

class _SharedBackgroundChannelRouter {
  _SharedBackgroundChannelRouter(MethodChannel channel) {
    channel.setMethodCallHandler((MethodCall call) async {
      if (call.method == 'onBackgroundTaskExpired') {
        final expiredToken = call.arguments as int?;
        if (expiredToken != null) {
          final cb = _expiryCallbacks.remove(expiredToken);
          cb?.call(expiredToken);
        }
      }
    });
  }

  final Map<int, void Function(int)> _expiryCallbacks = {};

  void registerExpiry(int token, void Function(int) callback) {
    _expiryCallbacks[token] = callback;
  }

  void removeExpiry(int token) {
    _expiryCallbacks.remove(token);
  }
}
