import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import 'tally_ffi_bindings.dart';
import 'tally_native_types.dart';

/// Top-level/static factory signature used by [IsolateTallyWorkerClient] to
/// create a [TallyNativeApi] inside the background Worker Isolate.
typedef TallyNativeApiFactory = TallyNativeApi Function(String? libraryPath);

/// Atomic cancel-flag writer used by the UI isolate.
///
/// In production this binds directly to `tally_cancel_flag_set` (C11 atomic
/// release store). Tests using a pure-Dart fake worker without a native `.so`
/// may inject a custom writer.
typedef TallyCancelFlagWriter = void Function(Pointer<Int32> flag, int value);

/// Hook invoked after a Worker Isolate exits to reclaim any native engine
/// handles bound to [ownerEpoch] before a replacement worker can load weights.
///
/// Must return `>= 0` (number of destroyed handles) on success, or `< 0` /
/// throw on failure so the client retains [ownerEpoch] for retry and refuses
/// reloading until reclamation succeeds.
typedef TallyEpochReclaimer = FutureOr<int> Function(int ownerEpoch);

/// Allocates a unique non-zero owner epoch for a newly spawned Worker Isolate.
///
/// In production this binds directly to `tally_alloc_owner_epoch()` inside the
/// shared native dynamic library so epochs are process-wide unique across all
/// Dart parent isolates.
typedef TallyOwnerEpochAllocator = int Function();

int _reclaimNativeEpochInIsolate(String? libraryPath, int ownerEpoch) {
  return lookupNativeEpochReclaimer(libraryPath: libraryPath)(ownerEpoch);
}

/// Top-level wrapper so the closure passed to [Isolate.run] captures ONLY
/// sendable primitives ([libraryPath], [ownerEpoch]) and never captures an
/// enclosing [IsolateTallyWorkerClient] instance containing [ReceivePort]s.
Future<int> _runNativeEpochReclaimOffUiThread(
  String? libraryPath,
  int ownerEpoch,
) => Isolate.run<int>(
  () => _reclaimNativeEpochInIsolate(libraryPath, ownerEpoch),
);

TallyNativeApi _defaultNativeApiFactory(String? libraryPath) =>
    DynamicLibraryTallyNativeApi.open(libraryPath: libraryPath);

/// Abstraction over the execution host (real background Worker Isolate or
/// deterministic fake executor for unit tests).
abstract interface class TallyRuntimeExecutor {
  /// Optional hook invoked whenever the underlying worker isolate exits
  /// unexpectedly so higher-level backends can immediately drop `ready` state
  /// and force a clean reload on the next request.
  void Function()? get onWorkerExited;
  set onWorkerExited(void Function()? callback);

  Future<TallyMemoryQueryResult> queryAvailableMemory();
  Future<TallyRuntimeInfo> runtimeInfo();
  Future<int> availableMemoryBytes();
  Future<void> load(TallyEngineConfig config);
  Future<TallyPrefixStats> setPrefix(String systemPrefix, String prefixHash);

  /// Atomically reconciles the system-prompt KV prefix (pinning/re-filling if
  /// needed, or clearing KV when [systemPrefix] is empty) and runs constrained
  /// generation inside a single serialized worker command so Dart and native
  /// KV state can never diverge.
  Future<TallyGenerationResult> infer({
    required String systemPrefix,
    required String prefixHash,
    required String userSuffix,
    String? gbnfGrammar,
    required int maxTokens,
    void Function(String token)? onToken,
  });

  Future<void> cancel();
  Future<void> clearKv();
  Future<void> unload();
  Future<void> dispose();
}

/// Persistent background Worker Isolate client that executes all native FFI
/// operations off the Flutter UI thread.
///
/// Safety guarantees:
/// - **No premature free / no UAF**: Per-request native `Int32` cancel flags
///   are freed ONLY after the Worker confirms the synchronous C FFI call has
///   returned OR after the Worker Isolate's `onExit` listener fires. If
///   [dispose] times out waiting for a blocked native call, [dispose] returns
///   to the caller without calling `Isolate.kill` and keeps the cleanup
///   listeners + flag ownership alive until the worker actually exits.
/// - **Atomic cross-isolate cancel writes**: Cancel flag updates invoke the C
///   `tally_cancel_flag_set` release store (paired with acquire loads in C++).
/// - **Serialized startup/shutdown & crash recovery**: Registers `onExit` and
///   `onError` ports on `Isolate.spawn`, re-checks `_disposed` across every
///   `await`, and completes all pending requests if the worker exits
///   unexpectedly.
class IsolateTallyWorkerClient implements TallyRuntimeExecutor {
  IsolateTallyWorkerClient({
    this.libraryPath,
    this.apiFactory = _defaultNativeApiFactory,
    this.cancelFlagWriter,
    this.epochReclaimer,
    this.ownerEpochAllocator,
    this.disposeTimeout = const Duration(seconds: 5),
    this.onWorkerExited,
  });

  final String? libraryPath;
  final TallyNativeApiFactory apiFactory;
  final TallyCancelFlagWriter? cancelFlagWriter;
  final TallyEpochReclaimer? epochReclaimer;
  final TallyOwnerEpochAllocator? ownerEpochAllocator;
  final Duration disposeTimeout;

  @override
  void Function()? onWorkerExited;

  Isolate? _isolate;
  ReceivePort? _receivePort;
  ReceivePort? _exitPort;
  ReceivePort? _errorPort;
  SendPort? _workerSendPort;
  Completer<void>? _exitCompleter;
  Future<void>? _starting;
  Future<void>? _reclaimDrainInFlight;
  Future<void>? _disposing;
  bool _disposed = false;

  TallyCancelFlagWriter? _resolvedCancelWriter;
  TallyOwnerEpochAllocator? _resolvedEpochAllocator;

  int _nextRequestId = 1;
  int _cancelEpoch = 0;
  int _workerEpoch = 0;
  final Map<int, _PendingWorkerRequest> _pending = {};

  /// Epochs whose exited worker has NOT yet been confirmed reclaimed. Until
  /// this set is completely drained with non-negative results, spawning a new
  /// worker / reloading weights is refused to prevent duplicate resident models.
  final Set<int> _pendingReclaimEpochs = <int>{};

  /// Tracks ALL native cancel flags currently owned by in-flight or orphaned
  /// requests. Flags are ONLY removed and freed once the worker confirms FFI
  /// completion or the isolate exits.
  final Map<int, Pointer<Int32>> _ownedCancelFlags = {};

  /// Exposed for tests to assert clean isolate termination & zero leaked flags.
  bool get hasExited => _exitCompleter == null || _exitCompleter!.isCompleted;
  int get ownedCancelFlagCount => _ownedCancelFlags.length;
  int get pendingReclaimCount => _pendingReclaimEpochs.length;
  int get workerEpoch => _workerEpoch;

  int _allocateOwnerEpoch() {
    if (ownerEpochAllocator != null) {
      final epoch = ownerEpochAllocator!();
      if (epoch == 0) {
        throw const TallyNativeException(
          TallyErrorCode.internal,
          'ownerEpochAllocator returned invalid epoch 0',
        );
      }
      return epoch;
    }
    // Always allocate process-wide unique non-zero epochs from the shared
    // native library whenever no explicit ownerEpochAllocator is supplied,
    // even if a caller passes a custom/real epochReclaimer.
    final allocator = _resolvedEpochAllocator ??=
        lookupNativeOwnerEpochAllocator(libraryPath: libraryPath);
    final epoch = allocator();
    if (epoch == 0) {
      throw const TallyNativeException(
        TallyErrorCode.internal,
        'tally_alloc_owner_epoch returned invalid epoch 0',
      );
    }
    return epoch;
  }

  TallyCancelFlagWriter _requireCancelWriter() {
    if (_resolvedCancelWriter != null) return _resolvedCancelWriter!;
    if (cancelFlagWriter != null) {
      _resolvedCancelWriter = cancelFlagWriter;
      return cancelFlagWriter!;
    }
    // Real native paths (including custom factories wrapping
    // DynamicLibraryTallyNativeApi) MUST bind atomic tally_cancel_flag_set and
    // must NEVER silently degrade to a non-atomic Pointer.value write.
    final resolved = lookupNativeCancelFlagSetter(libraryPath: libraryPath);
    _resolvedCancelWriter = resolved;
    return resolved;
  }

  void _writeCancelFlag(Pointer<Int32> ptr, int value) {
    if (ptr == nullptr) return;
    _requireCancelWriter()(ptr, value);
  }

  Future<void> _drainPendingReclaims({required bool throwOnFailure}) async {
    // Wait for any already-running reclamation drain to settle first.
    while (_reclaimDrainInFlight != null) {
      final active = _reclaimDrainInFlight!;
      try {
        await active;
      } catch (_) {}
      if (identical(_reclaimDrainInFlight, active)) {
        _reclaimDrainInFlight = null;
      }
    }

    if (_pendingReclaimEpochs.isEmpty) return;

    Object? lastError;
    final drainFuture = () async {
      final libPath = libraryPath;
      final customReclaimer = epochReclaimer;
      final epochs = _pendingReclaimEpochs.toList(growable: false);
      for (final epoch in epochs) {
        try {
          final int rc;
          if (customReclaimer != null) {
            rc = await customReclaimer(epoch);
          } else {
            rc = await _runNativeEpochReclaimOffUiThread(libPath, epoch);
          }
          if (rc >= 0) {
            _pendingReclaimEpochs.remove(epoch);
          } else {
            lastError = 'reclaimer returned error code $rc for epoch $epoch';
          }
        } catch (e) {
          lastError = e;
        }
      }
    }();

    _reclaimDrainInFlight = drainFuture;
    try {
      await drainFuture;
    } finally {
      if (identical(_reclaimDrainInFlight, drainFuture)) {
        _reclaimDrainInFlight = null;
      }
    }

    if (_pendingReclaimEpochs.isNotEmpty && throwOnFailure) {
      throw TallyNativeException(
        TallyErrorCode.internal,
        'Failed to reclaim native engine for exited worker epoch(s) '
        '${_pendingReclaimEpochs.toList()}: $lastError',
      );
    }
  }

  Future<void> _ensureStarted() async {
    if (_disposed) {
      throw const TallyNativeException(
        TallyErrorCode.cancelled,
        'IsolateTallyWorkerClient has been disposed',
      );
    }
    // Wait for and retry any pending exited-worker engine reclamation; refuse
    // spawning a new worker / reloading weights until all previous engines are
    // confirmed reclaimed.
    await _drainPendingReclaims(throwOnFailure: true);
    if (_disposed) {
      throw const TallyNativeException(
        TallyErrorCode.cancelled,
        'IsolateTallyWorkerClient has been disposed',
      );
    }
    if (_workerSendPort != null) return;
    await (_starting ??= _startIsolate());
    if (_disposed || _workerSendPort == null) {
      throw const TallyNativeException(
        TallyErrorCode.cancelled,
        'IsolateTallyWorkerClient was disposed during startup',
      );
    }
  }

  Future<void> _startIsolate() async {
    // Allocate a process-wide unique non-zero owner epoch BEFORE spawning so
    // multiple parent isolates sharing the same dynamic library never collide.
    final ownerEpoch = _allocateOwnerEpoch();
    final readyCompleter = Completer<SendPort>();
    final exitCompleter = Completer<void>();
    final receivePort = ReceivePort();
    final exitPort = ReceivePort();
    final errorPort = ReceivePort();

    _receivePort = receivePort;
    _exitPort = exitPort;
    _errorPort = errorPort;
    _exitCompleter = exitCompleter;

    receivePort.listen((Object? message) {
      if (message is SendPort && !readyCompleter.isCompleted) {
        readyCompleter.complete(message);
        return;
      }
      if (message is Map<Object?, Object?>) {
        _handleWorkerMessage(message);
      }
    });

    errorPort.listen((Object? rawError) {
      final msg = rawError is List && rawError.isNotEmpty
          ? rawError.first.toString()
          : 'Worker isolate uncaught error: $rawError';
      _failAllPending(TallyNativeException(TallyErrorCode.internal, msg));
      if (!readyCompleter.isCompleted) {
        readyCompleter.completeError(
          TallyNativeException(TallyErrorCode.internal, msg),
        );
      }
    });

    exitPort.listen((Object? _) {
      _handleWorkerExited(readyCompleter, exitCompleter, ownerEpoch);
    });

    try {
      final spawned = await Isolate.spawn<_WorkerInitMessage>(
        _workerEntryPoint,
        _WorkerInitMessage(
          replyPort: receivePort.sendPort,
          libraryPath: libraryPath,
          apiFactory: apiFactory,
          ownerEpoch: ownerEpoch,
        ),
        onExit: exitPort.sendPort,
        onError: errorPort.sendPort,
        debugName: 'tally_llm_worker',
      );
      _isolate = spawned;

      final sendPort = await readyCompleter.future;
      if (_disposed) {
        // Disposed while spawn/handshake was in flight: immediately shut down
        // the newly created isolate cleanly so no orphan isolate leaks.
        _workerSendPort = sendPort;
        sendPort.send(<String, Object?>{'op': 'shutdown', 'id': 0});
        return;
      }
      _workerSendPort = sendPort;
    } catch (e) {
      _starting = null;
      if (_isolate == null) {
        receivePort.close();
        exitPort.close();
        errorPort.close();
        _receivePort = null;
        _exitPort = null;
        _errorPort = null;
        if (!exitCompleter.isCompleted) exitCompleter.complete();
        _exitCompleter = null;
      }
      rethrow;
    }
  }

  void _handleWorkerExited(
    Completer<SendPort> readyCompleter,
    Completer<void> exitCompleter,
    int exitedOwnerEpoch,
  ) {
    if (!readyCompleter.isCompleted) {
      readyCompleter.completeError(
        const TallyNativeException(
          TallyErrorCode.internal,
          'Worker isolate exited before handshake completed',
        ),
      );
    }
    _failAllPending(
      const TallyNativeException(
        TallyErrorCode.cancelled,
        'Worker isolate exited',
      ),
    );

    // Safe to free ALL owned native cancel flags now because the worker
    // isolate thread has definitively terminated.
    for (final flag in _ownedCancelFlags.values) {
      if (flag != nullptr) {
        calloc.free(flag);
      }
    }
    _ownedCancelFlags.clear();

    _receivePort?.close();
    _exitPort?.close();
    _errorPort?.close();
    _receivePort = null;
    _exitPort = null;
    _errorPort = null;
    _isolate = null;
    _workerSendPort = null;
    _starting = null;
    _workerEpoch++;

    // Always reclaim any native engine handle + Metal buffers bound to
    // exitedOwnerEpoch off the UI thread (independent of cancelFlagWriter).
    // If reclamation fails, exitedOwnerEpoch remains in _pendingReclaimEpochs
    // and _ensureStarted() refuses to reload until a retry succeeds.
    if (exitedOwnerEpoch > 0) {
      _pendingReclaimEpochs.add(exitedOwnerEpoch);
      unawaited(
        _drainPendingReclaims(throwOnFailure: false).whenComplete(() {
          if (!exitCompleter.isCompleted) {
            exitCompleter.complete();
          }
        }),
      );
    } else {
      if (!exitCompleter.isCompleted) {
        exitCompleter.complete();
      }
    }

    if (!_disposed) {
      onWorkerExited?.call();
    }
  }

  void _failAllPending(TallyNativeException error) {
    final entries = _pending.entries.toList(growable: false);
    _pending.clear();
    for (final entry in entries) {
      if (!entry.value.completer.isCompleted) {
        entry.value.completer.completeError(error);
      }
    }
  }

  void _releaseOwnedCancelFlag(int id) {
    final flag = _ownedCancelFlags.remove(id);
    if (flag != null && flag != nullptr) {
      calloc.free(flag);
    }
  }

  void _handleWorkerMessage(Map<Object?, Object?> msg) {
    final type = msg['type'] as String?;
    final id = msg['id'] as int?;
    if (id == null) return;
    final pending = _pending[id];

    if (type == 'token') {
      if (pending != null && !pending.cancelled && pending.onToken != null) {
        final chunk = msg['chunk'] as String?;
        if (chunk != null && chunk.isNotEmpty) {
          pending.onToken!(chunk);
        }
      }
      return;
    }

    if (type == 'ok') {
      _pending.remove(id);
      // C FFI call has returned cleanly; safe to free its cancel flag now.
      _releaseOwnedCancelFlag(id);
      if (pending != null && !pending.completer.isCompleted) {
        pending.completer.complete(msg['data']);
      }
      return;
    }

    if (type == 'error') {
      _pending.remove(id);
      // C FFI call has returned cleanly; safe to free its cancel flag now.
      _releaseOwnedCancelFlag(id);
      final code = TallyErrorCode.fromCode(
        msg['code'] as int? ?? TallyErrorCode.internal.code,
      );
      final errorMessage = msg['message'] as String? ?? 'Worker error';
      if (pending != null && !pending.completer.isCompleted) {
        pending.completer.completeError(
          TallyNativeException(code, errorMessage),
        );
      }
    }
  }

  Future<Object?> _sendCommand(
    String op, {
    Map<String, Object?> payload = const {},
    void Function(String token)? onToken,
    bool withCancelFlag = false,
  }) async {
    // Capture cancel epoch BEFORE the first await so same-turn cancel() calls
    // invoked before _ensureStarted() resumes are never missed.
    final cancelEpoch = _cancelEpoch;
    await _ensureStarted();
    final sendPort = _workerSendPort;
    if (_disposed || sendPort == null) {
      throw const TallyNativeException(
        TallyErrorCode.cancelled,
        'IsolateTallyWorkerClient is shutting down',
      );
    }
    if (withCancelFlag && _cancelEpoch != cancelEpoch) {
      throw const _PreDispatchCancelledException();
    }

    final id = _nextRequestId++;
    Pointer<Int32>? cancelFlag;
    if (withCancelFlag) {
      // Resolve the atomic C11 writer BEFORE publishing any pointer; if the
      // symbol is unavailable on a real native path, refuse to enqueue and
      // free any unpublished allocation cleanly.
      final writer = _requireCancelWriter();
      cancelFlag = calloc<Int32>();
      try {
        writer(cancelFlag, 0);
      } catch (_) {
        calloc.free(cancelFlag);
        rethrow;
      }
      _ownedCancelFlags[id] = cancelFlag;
    }

    final pending = _PendingWorkerRequest(
      completer: Completer<Object?>(),
      onToken: onToken,
      cancelFlag: cancelFlag,
    );
    _pending[id] = pending;

    final message = <String, Object?>{
      'op': op,
      'id': id,
      if (cancelFlag != null) 'cancelAddr': cancelFlag.address,
      ...payload,
    };
    try {
      sendPort.send(message);
    } catch (_) {
      _pending.remove(id);
      _releaseOwnedCancelFlag(id);
      rethrow;
    }
    return pending.completer.future;
  }

  @override
  Future<TallyMemoryQueryResult> queryAvailableMemory() async {
    final data = await _sendCommand('queryAvailableMemory');
    return TallyMemoryQueryResult.fromMap(data! as Map<Object?, Object?>);
  }

  @override
  Future<TallyRuntimeInfo> runtimeInfo() async {
    final data = await _sendCommand('runtimeInfo');
    return TallyRuntimeInfo.fromMap(data! as Map<Object?, Object?>);
  }

  @override
  Future<int> availableMemoryBytes() async {
    final data = await _sendCommand('availableMemoryBytes');
    return data! as int;
  }

  @override
  Future<void> load(TallyEngineConfig config) async {
    await _sendCommand('load', payload: {'config': config.toMap()});
  }

  @override
  Future<TallyPrefixStats> setPrefix(
    String systemPrefix,
    String prefixHash,
  ) async {
    try {
      final data = await _sendCommand(
        'setPrefix',
        payload: {'systemPrefix': systemPrefix, 'prefixHash': prefixHash},
        withCancelFlag: true,
      );
      return TallyPrefixStats.fromMap(data! as Map<Object?, Object?>);
    } on _PreDispatchCancelledException {
      return const TallyPrefixStats(
        promptTokens: 0,
        cacheHit: false,
        prefillMs: 0.0,
        cancelled: true,
      );
    }
  }

  @override
  Future<TallyGenerationResult> infer({
    required String systemPrefix,
    required String prefixHash,
    required String userSuffix,
    String? gbnfGrammar,
    required int maxTokens,
    void Function(String token)? onToken,
  }) async {
    try {
      final data = await _sendCommand(
        'infer',
        payload: {
          'systemPrefix': systemPrefix,
          'prefixHash': prefixHash,
          'userSuffix': userSuffix,
          'gbnfGrammar': gbnfGrammar,
          'maxTokens': maxTokens,
        },
        onToken: onToken,
        withCancelFlag: true,
      );
      return TallyGenerationResult.fromMap(data! as Map<Object?, Object?>);
    } on _PreDispatchCancelledException {
      return const TallyGenerationResult(
        text: '',
        backendName: 'cpu',
        ttftMs: 0.0,
        prefillMs: 0.0,
        decodeMs: 0.0,
        promptTokens: 0,
        cachedPrefixTokens: 0,
        generatedTokens: 0,
        cancelled: true,
        peakRssBytes: 0,
        stopReason: TallyStopReason.cancelled,
      );
    }
  }

  @override
  Future<void> cancel() async {
    _cancelEpoch++;
    for (final req in _pending.values) {
      req.cancelled = true;
      final ptr = req.cancelFlag;
      if (ptr != null && ptr != nullptr) {
        _writeCancelFlag(ptr, 1);
      }
    }
    for (final ptr in _ownedCancelFlags.values) {
      if (ptr != nullptr) {
        _writeCancelFlag(ptr, 1);
      }
    }
  }

  @override
  Future<void> clearKv() async {
    if (_disposed || _workerSendPort == null) return;
    await cancel();
    await _sendCommand('clearKv');
  }

  @override
  Future<void> unload() async {
    if (_disposed) return;
    if (_workerSendPort == null) {
      if (_starting != null) {
        try {
          await _starting;
        } catch (_) {
          return;
        }
      }
      if (_disposed || _workerSendPort == null) return;
    }
    await cancel();
    await _sendCommand('unload');
  }

  @override
  Future<void> dispose() => _disposing ??= _doDispose();

  Future<void> _doDispose() async {
    _disposed = true;
    await cancel();

    // If startup is still in progress, wait briefly for handshake so we can
    // send an orderly shutdown command rather than leaking an isolate.
    final starting = _starting;
    if (starting != null) {
      try {
        await starting.timeout(disposeTimeout);
      } catch (_) {
        // Startup failed or timed out; _startIsolate checks _disposed when it
        // finishes and will immediately send 'shutdown'.
      }
    }

    final sendPort = _workerSendPort;
    if (sendPort != null) {
      sendPort.send(<String, Object?>{'op': 'shutdown', 'id': 0});
    }

    final exitFuture = _exitCompleter?.future;
    if (exitFuture != null) {
      try {
        await exitFuture.timeout(disposeTimeout);
      } on TimeoutException {
        // Do NOT free _ownedCancelFlags and do NOT call Isolate.kill() while
        // C++ FFI may still be reading a cancel flag or holding native
        // handles. Unblock pending Dart callers cleanly and leave the
        // receive/exit ports armed so _handleWorkerExited() frees all flags
        // and closes ports the instant the native call exits.
        _failAllPending(
          const TallyNativeException(
            TallyErrorCode.cancelled,
            'Worker disposal timed out waiting for native call; cleanup '
            'deferred until worker exits',
          ),
        );
      }
    } else {
      _failAllPending(
        const TallyNativeException(TallyErrorCode.cancelled, 'Worker disposed'),
      );
      for (final flag in _ownedCancelFlags.values) {
        if (flag != nullptr) calloc.free(flag);
      }
      _ownedCancelFlags.clear();
    }
  }
}

class _PreDispatchCancelledException implements Exception {
  const _PreDispatchCancelledException();
}

class _PendingWorkerRequest {
  _PendingWorkerRequest({
    required this.completer,
    this.onToken,
    this.cancelFlag,
  });

  final Completer<Object?> completer;
  final void Function(String token)? onToken;
  final Pointer<Int32>? cancelFlag;
  bool cancelled = false;
}

class _WorkerInitMessage {
  const _WorkerInitMessage({
    required this.replyPort,
    required this.libraryPath,
    required this.apiFactory,
    required this.ownerEpoch,
  });

  final SendPort replyPort;
  final String? libraryPath;
  final TallyNativeApiFactory apiFactory;
  final int ownerEpoch;
}

void _workerEntryPoint(_WorkerInitMessage init) {
  final commands = ReceivePort();
  init.replyPort.send(commands.sendPort);

  TallyNativeApi? api;
  int engineHandle = 0;

  TallyNativeApi ensureApi() => api ??= init.apiFactory(init.libraryPath);

  void sendOk(int id, Object? data) {
    init.replyPort.send(<String, Object?>{
      'type': 'ok',
      'id': id,
      'data': data,
    });
  }

  void sendError(int id, Object error) {
    if (error is TallyNativeException) {
      init.replyPort.send(<String, Object?>{
        'type': 'error',
        'id': id,
        'code': error.code.code,
        'message': error.message,
      });
    } else {
      init.replyPort.send(<String, Object?>{
        'type': 'error',
        'id': id,
        'code': TallyErrorCode.internal.code,
        'message': error.toString(),
      });
    }
  }

  commands.listen((Object? raw) {
    if (raw is! Map<Object?, Object?>) return;
    final op = raw['op'] as String?;
    final id = raw['id'] as int? ?? 0;

    try {
      switch (op) {
        case 'queryAvailableMemory':
          final result = ensureApi().queryAvailableMemory();
          sendOk(id, result.toMap());
          break;

        case 'runtimeInfo':
          final info = ensureApi().runtimeInfo();
          sendOk(id, info.toMap());
          break;

        case 'availableMemoryBytes':
          final bytes = ensureApi().availableMemoryBytes();
          sendOk(id, bytes);
          break;

        case 'load':
          final native = ensureApi();
          if (engineHandle != 0) {
            native.destroyEngine(engineHandle);
            engineHandle = 0;
          }
          final cfg = TallyEngineConfig.fromMap(
            raw['config']! as Map<Object?, Object?>,
          );
          engineHandle = native.createEngine(cfg, ownerEpoch: init.ownerEpoch);
          sendOk(id, null);
          break;

        case 'setPrefix':
          if (engineHandle == 0) {
            throw const TallyNativeException(
              TallyErrorCode.invalidArg,
              'Engine is not loaded',
            );
          }
          final cancelAddr = raw['cancelAddr'] as int? ?? 0;
          final stats = ensureApi().setPrefix(
            engineHandle,
            raw['systemPrefix'] as String? ?? '',
            raw['prefixHash'] as String? ?? '',
            cancelFlagAddress: cancelAddr,
          );
          sendOk(id, stats.toMap());
          break;

        case 'infer':
          if (engineHandle == 0) {
            throw const TallyNativeException(
              TallyErrorCode.invalidArg,
              'Engine is not loaded',
            );
          }
          final native = ensureApi();
          final cancelAddr = raw['cancelAddr'] as int? ?? 0;
          final systemPrefix = raw['systemPrefix'] as String? ?? '';
          final prefixHash = raw['prefixHash'] as String? ?? '';

          // Atomic prefix reconciliation inside the same FIFO worker command:
          // C++ prefix_hash is the single source of truth; empty prefix
          // explicitly clears KV so no prior ledger's accounts can remain.
          TallyPrefixStats? prefixStats;
          if (systemPrefix.isNotEmpty) {
            final pStats = native.setPrefix(
              engineHandle,
              systemPrefix,
              prefixHash,
              cancelFlagAddress: cancelAddr,
            );
            if (pStats.cancelled) {
              sendOk(
                id,
                const TallyGenerationResult(
                  text: '',
                  backendName: 'cpu',
                  ttftMs: 0.0,
                  prefillMs: 0.0,
                  decodeMs: 0.0,
                  promptTokens: 0,
                  cachedPrefixTokens: 0,
                  generatedTokens: 0,
                  cancelled: true,
                  peakRssBytes: 0,
                  stopReason: TallyStopReason.cancelled,
                ).toMap(),
              );
              break;
            }
            prefixStats = pStats;
          } else {
            native.clearKv(engineHandle);
          }

          final generated = native.generate(
            handle: engineHandle,
            userSuffix: raw['userSuffix'] as String? ?? '',
            gbnfGrammar: raw['gbnfGrammar'] as String?,
            maxTokens: raw['maxTokens'] as int? ?? 512,
            cancelFlagAddress: cancelAddr,
            onToken: (String chunk) {
              init.replyPort.send(<String, Object?>{
                'type': 'token',
                'id': id,
                'chunk': chunk,
              });
            },
          );
          final result = (prefixStats != null && !prefixStats.cacheHit)
              ? TallyGenerationResult(
                  text: generated.text,
                  backendName: generated.backendName,
                  ttftMs: generated.ttftMs + prefixStats.prefillMs,
                  prefillMs: generated.prefillMs + prefixStats.prefillMs,
                  decodeMs: generated.decodeMs,
                  promptTokens: generated.promptTokens,
                  cachedPrefixTokens: 0,
                  generatedTokens: generated.generatedTokens,
                  cancelled: generated.cancelled,
                  peakRssBytes: generated.peakRssBytes,
                  stopReason: generated.stopReason,
                )
              : generated;
          sendOk(id, result.toMap());
          break;

        case 'clearKv':
          if (engineHandle != 0 && api != null) {
            api!.clearKv(engineHandle);
          }
          sendOk(id, null);
          break;

        case 'unload':
          if (engineHandle != 0 && api != null) {
            api!.destroyEngine(engineHandle);
            engineHandle = 0;
          }
          sendOk(id, null);
          break;

        case 'shutdown':
          if (engineHandle != 0 && api != null) {
            api!.destroyEngine(engineHandle);
            engineHandle = 0;
          }
          if (id != 0) {
            sendOk(id, null);
          }
          commands.close();
          break;

        default:
          sendError(
            id,
            TallyNativeException(
              TallyErrorCode.invalidArg,
              'Unknown worker op: $op',
            ),
          );
      }
    } catch (e) {
      sendError(id, e);
    }
  });
}
