import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Metadata for a local `.gguf` file returned by the platform document picker.
@immutable
class TallyPickedFile {
  const TallyPickedFile({
    required this.path,
    this.displayName,
    this.isTemporaryCopy = false,
  });

  /// Filesystem path readable by Dart `dart:io` [File].
  final String path;

  /// Human-readable original filename (when provided by the OS picker).
  final String? displayName;

  /// Whether [path] is a temporary staging copy owned by the app that should
  /// be deleted after verification/installation finishes or fails.
  final bool isTemporaryCopy;
}

/// Typed exception thrown by [TallyStorageBridge] platform calls.
class TallyStorageException implements Exception {
  const TallyStorageException(this.code, this.message);

  final String code;
  final String message;

  bool get isFileTooLarge => code == 'FILE_TOO_LARGE';

  @override
  String toString() => 'TallyStorageException($code): $message';
}

/// Platform storage bridge for iCloud backup exclusion and zero-dependency
/// native `.gguf` file picking.
abstract interface class TallyStorageBridge {
  /// Marks [path] (directory or file) as excluded from iOS iCloud backup
  /// (`NSURLIsExcludedFromBackupKey = true`). No-op returning `true` on
  /// non-iOS platforms.
  Future<bool> excludeFromBackup(String path);

  /// Opens the native system document picker so the user can select a local
  /// `.gguf` model file. Returns `null` if the user cancels.
  ///
  /// When [maxBytes] is provided, the native bridge aborts copying and throws
  /// [TallyStorageException] with `code == 'FILE_TOO_LARGE'` if the selected
  /// file exceeds [maxBytes].
  Future<TallyPickedFile?> pickLocalGgufFile({int? maxBytes});
}

/// Default [MethodChannel]-backed implementation talking to `TallyLlmPlugin`
/// on iOS (SwiftPM) and Android.
class MethodChannelTallyStorageBridge implements TallyStorageBridge {
  MethodChannelTallyStorageBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'com.zhangaccounting.tally_llm/storage';

  final MethodChannel _channel;

  @override
  Future<bool> excludeFromBackup(String path) async {
    if (kIsWeb || !Platform.isIOS) {
      return true;
    }
    try {
      final ok = await _channel.invokeMethod<bool>('excludeFromBackup', {
        'path': path,
      });
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      throw TallyStorageException(
        e.code,
        e.message ?? 'Failed to exclude path from backup',
      );
    }
  }

  @override
  Future<TallyPickedFile?> pickLocalGgufFile({int? maxBytes}) async {
    if (kIsWeb) return null;
    try {
      final raw = await _channel.invokeMethod<Object?>('pickLocalGgufFile', {
        if (maxBytes != null && maxBytes > 0) 'maxBytes': maxBytes,
      });
      if (raw == null) return null;
      if (raw is Map<Object?, Object?>) {
        final path = raw['path'] as String?;
        if (path == null || path.isEmpty) return null;
        return TallyPickedFile(
          path: path,
          displayName: raw['displayName'] as String?,
          isTemporaryCopy: raw['isTemporaryCopy'] == true,
        );
      }
      if (raw is String && raw.isNotEmpty) {
        return TallyPickedFile(path: raw);
      }
      return null;
    } on MissingPluginException catch (e) {
      throw TallyStorageException(
        'MISSING_PLUGIN',
        e.message ?? 'Storage picker channel is unavailable on this platform',
      );
    } on PlatformException catch (e) {
      throw TallyStorageException(
        e.code,
        e.message ?? 'Failed to pick local GGUF file',
      );
    }
  }
}
