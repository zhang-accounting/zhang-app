/// Thin C-ABI FFI plugin and background Worker Isolate client for on-device
/// Tally inference powered by `llama.cpp`.
library;

export 'src/tally_background_task.dart';
export 'src/tally_ffi_bindings.dart';
export 'src/tally_native_types.dart';
export 'src/tally_ocr_bridge.dart';
export 'src/tally_storage_bridge.dart';
export 'src/tally_worker_client.dart';
