import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

import 'tally_ffi_bindings.dart';
import 'tally_native_types.dart';

/// Top-level/static factory signature used by [IsolateTallyWorkerClient] to
/// create a [TallyNativeApi] inside the background Worker Isolate.
typedef TallyNativeApiFactory = TallyNativeApi Function(String? libraryPath);

TallyNativeApi _defaultNativeApiFactory(String? libraryPath) =>
    DynamicLibraryTallyNativeApi.open(libraryPath: libraryPath);

/// Abstraction over the execution host (real background Worker Isolate or
/// deterministic in-process fake executor for unit tests).
abstract interface class TallyRuntimeExecutor {
  Future<TallyRuntimeInfo> runtimeInfo();
  Future<int> availableMemoryBytes();
  Future<void> load(TallyEngineConfig config);
  Future<TallyPrefixStats> setPrefix(String systemPrefix, String prefixHash);
  Future<TallyGenerationResult> generate({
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
/// Cooperative cancellation uses a per-request native `Int32` flag allocated
/// via `calloc<Int32>()` whose integer address is passed to the Worker Isolate.
/// Calling [cancel] sets the atomic flag immediately from the UI isolate so the
/// native decode/prefill loop aborts within milliseconds without waiting on
/// Isolate message delivery.
class IsolateTallyWorkerClient implements TallyRuntimeExecutor {
  IsolateTallyWorkerClient({
    this.libraryPath,
    this.apiFactory = _defaultNativeApiFactory,
  });

  final String? libraryPath;
  final TallyNativeApiFactory apiFactory;

  Isolate? _isolate;
  ReceivePort? _receivePort;
  SendPort? _workerSendPort;
  Future<void>? _starting;
  bool _disposed = false;

  int _nextRequestId = 1;
  final Map<int, _PendingWorkerRequest> _pending = {};

  Future<void> _ensureStarted() {
    if (_disposed) {
      throw const TallyNativeException(
        TallyErrorCode.internal,
        'IsolateTallyWorkerClient has been disposed',
      );
    }
    if (_workerSendPort != null) return Future<void>.value();
    return _starting ??= _startIsolate();
  }

  Future<void> _startIsolate() async {
    final readyCompleter = Completer<SendPort>();
    final port = ReceivePort();
    _receivePort = port;

    port.listen((Object? message) {
      if (message is SendPort && !readyCompleter.isCompleted) {
        readyCompleter.complete(message);
        return;
      }
      if (message is Map<Object?, Object?>) {
        _handleWorkerMessage(message);
      }
    });

    try {
      _isolate = await Isolate.spawn<_WorkerInitMessage>(
        _workerEntryPoint,
        _WorkerInitMessage(
          replyPort: port.sendPort,
          libraryPath: libraryPath,
          apiFactory: apiFactory,
        ),
        debugName: 'tally_llm_worker',
      );
      _workerSendPort = await readyCompleter.future;
    } catch (e) {
      port.close();
      _receivePort = null;
      _starting = null;
      rethrow;
    }
  }

  void _handleWorkerMessage(Map<Object?, Object?> msg) {
    final type = msg['type'] as String?;
    final id = msg['id'] as int?;
    if (id == null) return;
    final pending = _pending[id];
    if (pending == null) return;

    if (type == 'token') {
      if (!pending.cancelled && pending.onToken != null) {
        final chunk = msg['chunk'] as String?;
        if (chunk != null && chunk.isNotEmpty) {
          pending.onToken!(chunk);
        }
      }
      return;
    }

    if (type == 'ok') {
      _pending.remove(id);
      pending.releaseCancelFlag();
      if (!pending.completer.isCompleted) {
        pending.completer.complete(msg['data']);
      }
      return;
    }

    if (type == 'error') {
      _pending.remove(id);
      pending.releaseCancelFlag();
      final code = TallyErrorCode.fromCode(
        msg['code'] as int? ?? TallyErrorCode.internal.code,
      );
      final errorMessage = msg['message'] as String? ?? 'Worker error';
      if (!pending.completer.isCompleted) {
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
    await _ensureStarted();
    final id = _nextRequestId++;
    Pointer<Int32>? cancelFlag;
    if (withCancelFlag) {
      cancelFlag = calloc<Int32>();
      cancelFlag.value = 0;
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
    _workerSendPort!.send(message);
    return pending.completer.future;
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
    final data = await _sendCommand(
      'setPrefix',
      payload: {'systemPrefix': systemPrefix, 'prefixHash': prefixHash},
    );
    return TallyPrefixStats.fromMap(data! as Map<Object?, Object?>);
  }

  @override
  Future<TallyGenerationResult> generate({
    required String userSuffix,
    String? gbnfGrammar,
    required int maxTokens,
    void Function(String token)? onToken,
  }) async {
    final data = await _sendCommand(
      'generate',
      payload: {
        'userSuffix': userSuffix,
        'gbnfGrammar': gbnfGrammar,
        'maxTokens': maxTokens,
      },
      onToken: onToken,
      withCancelFlag: true,
    );
    return TallyGenerationResult.fromMap(data! as Map<Object?, Object?>);
  }

  @override
  Future<void> cancel() async {
    for (final req in _pending.values) {
      req.markCancelled();
    }
  }

  @override
  Future<void> clearKv() async {
    if (_workerSendPort == null) return;
    await cancel();
    await _sendCommand('clearKv');
  }

  @override
  Future<void> unload() async {
    if (_workerSendPort == null) return;
    await cancel();
    await _sendCommand('unload');
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await cancel();
    if (_workerSendPort != null) {
      try {
        final id = _nextRequestId++;
        final pending = _PendingWorkerRequest(completer: Completer<Object?>());
        _pending[id] = pending;
        _workerSendPort!.send(<String, Object?>{'op': 'shutdown', 'id': id});
        await pending.completer.future.timeout(const Duration(seconds: 5));
      } catch (_) {
        // Best-effort graceful shutdown; kill isolate below if timed out.
      }
    }
    for (final pending in _pending.values) {
      pending.releaseCancelFlag();
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(
          const TallyNativeException(
            TallyErrorCode.cancelled,
            'Worker disposed',
          ),
        );
      }
    }
    _pending.clear();
    _receivePort?.close();
    _receivePort = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _workerSendPort = null;
    _starting = null;
  }
}

class _PendingWorkerRequest {
  _PendingWorkerRequest({
    required this.completer,
    this.onToken,
    this.cancelFlag,
  });

  final Completer<Object?> completer;
  final void Function(String token)? onToken;
  Pointer<Int32>? cancelFlag;
  bool cancelled = false;

  void markCancelled() {
    cancelled = true;
    final ptr = cancelFlag;
    if (ptr != null && ptr != nullptr) {
      ptr.value = 1;
    }
  }

  void releaseCancelFlag() {
    final ptr = cancelFlag;
    if (ptr != null && ptr != nullptr) {
      cancelFlag = null;
      calloc.free(ptr);
    }
  }
}

class _WorkerInitMessage {
  const _WorkerInitMessage({
    required this.replyPort,
    required this.libraryPath,
    required this.apiFactory,
  });

  final SendPort replyPort;
  final String? libraryPath;
  final TallyNativeApiFactory apiFactory;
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
          engineHandle = native.createEngine(cfg);
          sendOk(id, null);
          break;

        case 'setPrefix':
          if (engineHandle == 0) {
            throw const TallyNativeException(
              TallyErrorCode.invalidArg,
              'Engine is not loaded',
            );
          }
          final stats = ensureApi().setPrefix(
            engineHandle,
            raw['systemPrefix'] as String? ?? '',
            raw['prefixHash'] as String? ?? '',
          );
          sendOk(id, stats.toMap());
          break;

        case 'generate':
          if (engineHandle == 0) {
            throw const TallyNativeException(
              TallyErrorCode.invalidArg,
              'Engine is not loaded',
            );
          }
          final cancelAddr = raw['cancelAddr'] as int? ?? 0;
          final result = ensureApi().generate(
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
          sendOk(id, null);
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
