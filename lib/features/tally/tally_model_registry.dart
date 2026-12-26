import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Download source mode selectable by the user in Settings.
enum TallyDownloadSource {
  huggingFace('hugging_face'),
  mirror('mirror'),
  custom('custom');

  const TallyDownloadSource(this.storageKey);

  final String storageKey;

  static TallyDownloadSource fromStorageKey(String? raw) {
    for (final value in values) {
      if (value.storageKey == raw) return value;
    }
    return TallyDownloadSource.huggingFace;
  }
}

/// Provenance recorded when a model finishes installing on disk.
enum TallyInstalledSource {
  huggingFace('hugging_face'),
  mirror('mirror'),
  custom('custom'),
  localImport('local_import');

  const TallyInstalledSource(this.storageKey);

  final String storageKey;

  static TallyInstalledSource? fromStorageKey(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    for (final value in values) {
      if (value.storageKey == raw) return value;
    }
    return null;
  }

  static TallyInstalledSource fromDownloadSource(TallyDownloadSource source) =>
      switch (source) {
        TallyDownloadSource.huggingFace => TallyInstalledSource.huggingFace,
        TallyDownloadSource.mirror => TallyInstalledSource.mirror,
        TallyDownloadSource.custom => TallyInstalledSource.custom,
      };
}

/// Validation failure reasons for a user-supplied custom model download URL.
enum TallyCustomUrlValidationError {
  empty,
  invalidUri,
  unsupportedScheme,
  missingHost,
}

/// Validates a custom download URL strictly: must be a well-formed `http` or
/// `https` URI with a non-empty host and no embedded whitespace/control chars.
///
/// Returns `null` when valid.
TallyCustomUrlValidationError? validateTallyCustomUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return TallyCustomUrlValidationError.empty;
  }
  if (RegExp(r'[\s\x00-\x1F\x7F]').hasMatch(trimmed)) {
    return TallyCustomUrlValidationError.invalidUri;
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme) {
    return TallyCustomUrlValidationError.invalidUri;
  }
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    return TallyCustomUrlValidationError.unsupportedScheme;
  }
  if (!uri.hasAuthority || uri.host.isEmpty) {
    return TallyCustomUrlValidationError.missingHost;
  }
  final host = uri.host;
  if (host.startsWith('.') || host.endsWith('.')) {
    return TallyCustomUrlValidationError.missingHost;
  }
  if (uri.hasPort && (uri.port <= 0 || uri.port > 65535)) {
    return TallyCustomUrlValidationError.invalidUri;
  }
  return null;
}

/// Immutable specification for a pinned on-device Tally GGUF artifact.
@immutable
class TallyModelSpec {
  const TallyModelSpec({
    required this.id,
    required this.displayName,
    required this.quantization,
    required this.repo,
    required this.revision,
    required this.fileName,
    required this.expectedBytes,
    required this.expectedSha256,
    required this.huggingFaceUrl,
    required this.mirrorUrl,
  });

  final String id;
  final String displayName;
  final String quantization;
  final String repo;
  final String revision;
  final String fileName;
  final int expectedBytes;
  final String expectedSha256;
  final String huggingFaceUrl;
  final String mirrorUrl;

  /// Human-readable MiB size string (e.g. `271.5 MB`).
  String get formattedSize => formatTallySizeMb(expectedBytes);

  /// Resolves the download URL for [source] (returns `null` when [source] is
  /// [TallyDownloadSource.custom] and [customUrl] fails validation).
  String? resolveUrl(TallyDownloadSource source, {String customUrl = ''}) {
    switch (source) {
      case TallyDownloadSource.huggingFace:
        return huggingFaceUrl;
      case TallyDownloadSource.mirror:
        return mirrorUrl;
      case TallyDownloadSource.custom:
        if (validateTallyCustomUrl(customUrl) != null) return null;
        return customUrl.trim();
    }
  }
}

/// Built-in immutable registry of pinned Tally model artifacts.
abstract final class TallyModelRegistry {
  /// Relative directory inside `ApplicationSupportDirectory` where models live.
  static const String relativeModelDir = 'models/tally-1';

  /// Standard GGUF file header magic (`"GGUF"` in ASCII).
  static const List<int> ggufMagicBytes = <int>[0x47, 0x47, 0x55, 0x46];

  /// Default pinned primary model (`Tally-1 0.6B` `v1.0.0` `Q4_K_M`, 271.5 MiB).
  static const TallyModelSpec defaultModel = TallyModelSpec(
    id: 'tally-1-0.6b-q4_k_m',
    displayName: 'Tally-1 0.6B',
    quantization: 'Q4_K_M',
    repo: 'Kilerd/tally-1-0.6b',
    revision: 'v1.0.0',
    fileName: 'tally-1-0.6b-v1.0.0-Q4_K_M.gguf',
    expectedBytes: 284642208,
    expectedSha256:
        '8ecd780c1381a2a0c886c32f8a083efbc0b8d52860d332ae0b2d1ca9be6e6906',
    huggingFaceUrl: 'https://huggingface.co/Kilerd/tally-1-0.6b/resolve/v1.0.0/tally-1-0.6b-v1.0.0-Q4_K_M.gguf',
    mirrorUrl: 'https://hf-mirror.com/Kilerd/tally-1-0.6b/resolve/v1.0.0/tally-1-0.6b-v1.0.0-Q4_K_M.gguf',
  );

  static const List<TallyModelSpec> models = <TallyModelSpec>[defaultModel];
}

/// Formats [bytes] as a MiB display string with one decimal place (`271.5 MB`).
String formatTallySizeMb(int bytes) {
  final mb = bytes / (1024 * 1024);
  return '${mb.toStringAsFixed(1)} MB';
}

/// Formats transfer speed in bytes/sec (`4.2 MB/s`, `512 KB/s`, `0 B/s`).
String formatTallyTransferSpeed(double bytesPerSecond) {
  if (!bytesPerSecond.isFinite || bytesPerSecond <= 0) {
    return '0 B/s';
  }
  const kb = 1024.0;
  const mb = 1024.0 * 1024.0;
  if (bytesPerSecond >= mb) {
    return '${(bytesPerSecond / mb).toStringAsFixed(1)} MB/s';
  }
  if (bytesPerSecond >= kb) {
    return '${(bytesPerSecond / kb).toStringAsFixed(0)} KB/s';
  }
  return '${bytesPerSecond.round()} B/s';
}

/// Trusted verification receipt persisted after a full streaming SHA-256 pass.
///
/// On app restart, `initialize()` checks the file's `GGUF` magic, exact size,
/// and `lastModified` timestamp against this receipt. If the receipt is missing
/// or does not match (for example if the file was modified externally with the
/// same length), `initialize()` re-runs full Isolate SHA-256 verification.
@immutable
class TallyVerifiedFileReceipt {
  const TallyVerifiedFileReceipt({
    required this.modelId,
    required this.fileName,
    required this.sizeBytes,
    required this.modifiedMillis,
    required this.sha256,
  });

  final String modelId;
  final String fileName;
  final int sizeBytes;
  final int modifiedMillis;
  final String sha256;

  bool matches({
    required TallyModelSpec spec,
    required int actualSizeBytes,
    required int actualModifiedMillis,
  }) {
    return modelId == spec.id &&
        fileName == spec.fileName &&
        sizeBytes == spec.expectedBytes &&
        actualSizeBytes == spec.expectedBytes &&
        modifiedMillis == actualModifiedMillis &&
        sha256.toLowerCase() == spec.expectedSha256.toLowerCase();
  }

  String toJsonString() => jsonEncode(<String, Object?>{
    'modelId': modelId,
    'fileName': fileName,
    'sizeBytes': sizeBytes,
    'modifiedMillis': modifiedMillis,
    'sha256': sha256,
  });

  static TallyVerifiedFileReceipt? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<Object?, Object?>) return null;
      final modelId = decoded['modelId'];
      final fileName = decoded['fileName'];
      final sizeBytes = decoded['sizeBytes'];
      final modifiedMillis = decoded['modifiedMillis'];
      final sha256 = decoded['sha256'];
      if (modelId is! String ||
          fileName is! String ||
          sizeBytes is! int ||
          modifiedMillis is! int ||
          sha256 is! String) {
        return null;
      }
      return TallyVerifiedFileReceipt(
        modelId: modelId,
        fileName: fileName,
        sizeBytes: sizeBytes,
        modifiedMillis: modifiedMillis,
        sha256: sha256,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is TallyVerifiedFileReceipt &&
        other.modelId == modelId &&
        other.fileName == fileName &&
        other.sizeBytes == sizeBytes &&
        other.modifiedMillis == modifiedMillis &&
        other.sha256 == sha256;
  }

  @override
  int get hashCode =>
      Object.hash(modelId, fileName, sizeBytes, modifiedMillis, sha256);
}

/// Persisted user preferences for on-device Tally model distribution and usage.
@immutable
class TallyModelPreferences {
  const TallyModelPreferences({
    this.enabled = true,
    this.sourceMode = TallyDownloadSource.huggingFace,
    this.customUrl = '',
    this.dismissedOnboardingBanner = false,
    this.installedSource,
  });

  final bool enabled;
  final TallyDownloadSource sourceMode;
  final String customUrl;
  final bool dismissedOnboardingBanner;
  final TallyInstalledSource? installedSource;

  TallyModelPreferences copyWith({
    bool? enabled,
    TallyDownloadSource? sourceMode,
    String? customUrl,
    bool? dismissedOnboardingBanner,
    Object? installedSource = _sentinel,
  }) {
    return TallyModelPreferences(
      enabled: enabled ?? this.enabled,
      sourceMode: sourceMode ?? this.sourceMode,
      customUrl: customUrl ?? this.customUrl,
      dismissedOnboardingBanner:
          dismissedOnboardingBanner ?? this.dismissedOnboardingBanner,
      installedSource: identical(installedSource, _sentinel)
          ? this.installedSource
          : installedSource as TallyInstalledSource?,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is TallyModelPreferences &&
        other.enabled == enabled &&
        other.sourceMode == sourceMode &&
        other.customUrl == customUrl &&
        other.dismissedOnboardingBanner == dismissedOnboardingBanner &&
        other.installedSource == installedSource;
  }

  @override
  int get hashCode => Object.hash(
    enabled,
    sourceMode,
    customUrl,
    dismissedOnboardingBanner,
    installedSource,
  );
}

const Object _sentinel = Object();

/// [SharedPreferences]-backed persistence store for [TallyModelPreferences]
/// and [TallyVerifiedFileReceipt].
class TallyModelPreferencesStore {
  TallyModelPreferencesStore(this._prefs);

  static const String keyEnabled = 'tally.model.enabled';
  static const String keySourceMode = 'tally.model.source_mode';
  static const String keyCustomUrl = 'tally.model.custom_url';
  static const String keyDismissedOnboardingBanner =
      'tally.model.dismissed_onboarding_banner';
  static const String keyInstalledSource = 'tally.model.installed_source';
  static const String keyVerifiedReceipt = 'tally.model.verified_receipt';

  final SharedPreferences _prefs;

  TallyModelPreferences load() {
    return TallyModelPreferences(
      enabled: _prefs.getBool(keyEnabled) ?? true,
      sourceMode: TallyDownloadSource.fromStorageKey(
        _prefs.getString(keySourceMode),
      ),
      customUrl: _prefs.getString(keyCustomUrl) ?? '',
      dismissedOnboardingBanner:
          _prefs.getBool(keyDismissedOnboardingBanner) ?? false,
      installedSource: TallyInstalledSource.fromStorageKey(
        _prefs.getString(keyInstalledSource),
      ),
    );
  }

  TallyVerifiedFileReceipt? loadVerifiedReceipt() =>
      TallyVerifiedFileReceipt.tryParse(_prefs.getString(keyVerifiedReceipt));

  Future<void> setEnabled(bool value) => _prefs.setBool(keyEnabled, value);

  Future<void> setSourceMode(TallyDownloadSource mode) =>
      _prefs.setString(keySourceMode, mode.storageKey);

  Future<void> setCustomUrl(String url) => _prefs.setString(keyCustomUrl, url);

  Future<void> setDismissedOnboardingBanner(bool value) =>
      _prefs.setBool(keyDismissedOnboardingBanner, value);

  Future<void> setInstalledSource(TallyInstalledSource? source) {
    if (source == null) {
      return _prefs.remove(keyInstalledSource);
    }
    return _prefs.setString(keyInstalledSource, source.storageKey);
  }

  Future<void> setVerifiedReceipt(TallyVerifiedFileReceipt? receipt) {
    if (receipt == null) {
      return _prefs.remove(keyVerifiedReceipt);
    }
    return _prefs.setString(keyVerifiedReceipt, receipt.toJsonString());
  }
}
