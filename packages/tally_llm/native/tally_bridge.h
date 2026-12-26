#ifndef TALLY_BRIDGE_H
#define TALLY_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#if defined(_WIN32)
#  define TALLY_API __declspec(dllexport)
#else
#  define TALLY_API __attribute__((visibility("default"))) __attribute__((used))
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define TALLY_BRIDGE_ABI_VERSION 2

typedef enum tally_error_code {
  TALLY_OK = 0,
  TALLY_ERR_INVALID_ARG = -1,
  TALLY_ERR_INSUFFICIENT_MEMORY = -2,
  TALLY_ERR_MODEL_LOAD = -3,
  TALLY_ERR_CONTEXT_INIT = -4,
  TALLY_ERR_TOKENIZE = -5,
  TALLY_ERR_DECODE = -6,
  TALLY_ERR_GRAMMAR = -7,
  TALLY_ERR_CANCELLED = -8,
  TALLY_ERR_CONTEXT_OVERFLOW = -9,
  TALLY_ERR_INTERNAL = -10
} tally_error_code;

typedef enum tally_stop_reason {
  TALLY_STOP_NONE = 0,
  TALLY_STOP_EOG = 1,
  TALLY_STOP_MAX_TOKENS = 2,
  TALLY_STOP_CONTEXT_FULL = 3,
  TALLY_STOP_CANCELLED = 4
} tally_stop_reason;

typedef struct tally_engine tally_engine;

/**
 * Configuration for creating a Tally inference engine instance.
 * All boolean flags use 32-bit integers (0 = false, non-zero = true) for
 * deterministic cross-ABI FFI struct layout.
 */
typedef struct tally_config {
  const char* model_path;
  uint32_t n_ctx;
  uint32_t n_batch;
  uint32_t n_ubatch;
  int32_t n_threads;
  int32_t n_threads_batch;
  int32_t n_gpu_layers;
  int32_t kv_cache_q8;
  int32_t flash_attn;
  int32_t use_mmap;
  int32_t reserved0;
  uint64_t min_available_memory_bytes;
} tally_config;

/**
 * Telemetry reported by tally_engine_set_prefix().
 */
typedef struct tally_prefix_stats {
  int32_t prompt_tokens;
  int32_t cache_hit;
  int32_t cancelled;
  int32_t reserved0;
  double prefill_ms;
} tally_prefix_stats;

/**
 * Output text and performance telemetry returned by tally_engine_generate().
 * Caller must release heap buffers via tally_result_free().
 */
typedef struct tally_generate_result {
  char* text;
  uint64_t text_len;
  char* backend_name;
  double ttft_ms;
  double prefill_ms;
  double decode_ms;
  int32_t prompt_tokens;
  int32_t cached_prefix_tokens;
  int32_t generated_tokens;
  int32_t cancelled;
  int32_t stop_reason;
  int32_t reserved0;
  uint64_t peak_rss_bytes;
} tally_generate_result;

/**
 * Streaming callback invoked on the calling thread with valid UTF-8 bytes
 * and explicit byte length.
 */
typedef void (*tally_token_callback)(const char* token_utf8,
                                     size_t token_len,
                                     void* user_data);

/** Returns the C-ABI version (TALLY_BRIDGE_ABI_VERSION). */
TALLY_API int32_t tally_abi_version(void);

/** Returns the thread-local error code from the last bridge call. */
TALLY_API int32_t tally_last_error_code(void);

/** Returns platform-tuned default configuration values (no Metal init). */
TALLY_API tally_config tally_config_default(void);

/**
 * Performs an atomic release store to a cancellation flag pointer shared
 * across isolates/threads. NULL-safe.
 */
TALLY_API void tally_cancel_flag_set(int32_t* flag, int32_t value);

/**
 * Performs an atomic acquire load from a cancellation flag pointer. Returns 0
 * if flag is NULL.
 */
TALLY_API int32_t tally_cancel_flag_get(const int32_t* flag);

/**
 * Lock-free atomic cancellation broadcast for urgent OS lifecycle callbacks
 * (such as iOS UIApplication background-task expiration handlers running
 * synchronously on the main thread). Aborts all currently in-flight prefill
 * and generation calls without blocking or affecting subsequent calls.
 */
TALLY_API void tally_signal_global_cancel(void);

/**
 * Queries currently available process/system memory without initializing GPU
 * backends.
 * - Returns 1 if available memory was obtained (note: *bytes_out may be 0 on
 *   iOS when os_proc_available_memory() reports over-limit pressure).
 * - Returns 0 if the platform could not report available memory.
 */
TALLY_API int32_t tally_query_available_memory(uint64_t* bytes_out);

/** Convenience wrapper returning available memory bytes, or 0 if unknown. */
TALLY_API uint64_t tally_available_memory_bytes(void);

/**
 * Atomically allocates a process-wide unique non-zero owner epoch across all
 * threads and Dart isolates sharing this dynamic library.
 */
TALLY_API uint64_t tally_alloc_owner_epoch(void);

/**
 * Creates a model + context engine handle.
 * On failure returns NULL, sets tally_last_error_code(), and optionally
 * populates *err_out (caller must free with tally_free_string()).
 */
TALLY_API tally_engine* tally_engine_create(
    const tally_config* cfg,
    char** err_out);

/**
 * Creates a model + context engine handle and atomically registers it under
 * owner_epoch before returning so no unowned handle window exists if the
 * caller exits immediately after creation. Passing owner_epoch == 0 creates an
 * unowned standalone handle (identical to tally_engine_create()).
 */
TALLY_API tally_engine* tally_engine_create_with_owner(
    const tally_config* cfg,
    uint64_t owner_epoch,
    char** err_out);

/**
 * Prefills and pins the ledger's static system prompt in the KV cache.
 * - Uses explicit byte lengths to prevent embedded-NUL truncation.
 * - If prefix_hash matches the currently pinned prefix, returns immediately
 *   with stats_out->cache_hit = 1 and prefill_ms = 0.0.
 * - cancel_flag_ptr may be NULL; when non-NULL, setting it via
 *   tally_cancel_flag_set() aborts prefill and returns TALLY_ERR_CANCELLED.
 */
TALLY_API int32_t tally_engine_set_prefix(
    tally_engine* handle,
    const char* system_prefix_utf8,
    size_t system_prefix_len,
    const char* prefix_hash_utf8,
    size_t prefix_hash_len,
    int32_t* cancel_flag_ptr,
    tally_prefix_stats* stats_out,
    char** err_out);

/**
 * Generates constrained output for user_suffix_utf8 while reusing the pinned
 * system-prompt KV prefix [0, n_keep).
 *
 * - user_suffix_len must be > 0 (empty suffix returns TALLY_ERR_INVALID_ARG).
 * - gbnf_grammar_utf8 may be NULL or gbnf_grammar_len == 0 for greedy decoding.
 * - cancel_flag_ptr may be NULL; set via tally_cancel_flag_set() from another
 *   thread/isolate to abort promptly.
 * - Caller must release result_out via tally_result_free().
 */
TALLY_API int32_t tally_engine_generate(
    tally_engine* handle,
    const char* user_suffix_utf8,
    size_t user_suffix_len,
    const char* gbnf_grammar_utf8,
    size_t gbnf_grammar_len,
    int32_t max_tokens,
    int32_t* cancel_flag_ptr,
    tally_token_callback token_cb,
    void* user_data,
    tally_generate_result* result_out,
    char** err_out);

/** Clears all KV cache entries and unpins any cached system prefix. */
TALLY_API void tally_engine_clear_kv(tally_engine* handle);

/** Destroys the engine and releases llama_context, llama_model, and buffers. */
TALLY_API void tally_engine_destroy(tally_engine* handle);

/**
 * Associates a live engine handle with a non-zero worker owner epoch so an
 * unexpected isolate termination can reclaim the native engine and GPU buffers
 * via tally_engine_destroy_for_epoch().
 */
TALLY_API void tally_engine_bind_owner_epoch(tally_engine* handle,
                                             uint64_t owner_epoch);

/**
 * Atomically extracts and destroys all live engines bound to owner_epoch
 * without heap allocation. Shares one-shot ownership extraction with
 * tally_engine_destroy() so double-free is impossible.
 * - Returns >= 0 (number of destroyed engines) on success.
 * - Returns -1 if owner_epoch == 0 (invalid argument) or on internal failure.
 */
TALLY_API int32_t tally_engine_destroy_for_epoch(uint64_t owner_epoch);

/** Returns the number of currently live engine handles in this process. */
TALLY_API int32_t tally_active_engine_count(void);

/**
 * Returns a heap-allocated JSON string describing runtime backend capabilities,
 * architecture ABI, Metal/FlashAttn/Q8_0 KV support, thread recommendations,
 * and available memory WITHOUT initializing GPU devices or shaders.
 * Caller must free with tally_free_string().
 */
TALLY_API char* tally_runtime_info(void);

/** Releases a heap string allocated by the bridge (NULL-safe). */
TALLY_API void tally_free_string(char* str);

/** Releases heap fields inside tally_generate_result and zeroes it (NULL-safe). */
TALLY_API void tally_result_free(tally_generate_result* result);

#ifdef __cplusplus
}
#endif

#endif  // TALLY_BRIDGE_H
