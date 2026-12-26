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

#define TALLY_BRIDGE_ABI_VERSION 1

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
  double prefill_ms;
} tally_prefix_stats;

/**
 * Output text and performance telemetry returned by tally_engine_generate().
 * Caller must release heap buffers via tally_result_free().
 */
typedef struct tally_generate_result {
  char* text;
  char* backend_name;
  double ttft_ms;
  double prefill_ms;
  double decode_ms;
  int32_t prompt_tokens;
  int32_t cached_prefix_tokens;
  int32_t generated_tokens;
  int32_t cancelled;
  uint64_t peak_rss_bytes;
} tally_generate_result;

/**
 * Streaming callback invoked on the calling thread with valid UTF-8 chunks.
 */
typedef void (*tally_token_callback)(const char* token_utf8, void* user_data);

/** Returns the C-ABI version (TALLY_BRIDGE_ABI_VERSION). */
TALLY_API int32_t tally_abi_version(void);

/** Returns the thread-local error code from the last bridge call. */
TALLY_API int32_t tally_last_error_code(void);

/** Returns platform-tuned default configuration values. */
TALLY_API tally_config tally_config_default(void);

/**
 * Creates a model + context engine handle.
 * On failure returns NULL, sets tally_last_error_code(), and optionally
 * populates *err_out (caller must free with tally_free_string()).
 */
TALLY_API tally_engine* tally_engine_create(
    const tally_config* cfg,
    char** err_out);

/**
 * Prefills and pins the ledger's static system prompt in the KV cache.
 * If prefix_hash_utf8 matches the currently pinned prefix, returns immediately
 * with stats_out->cache_hit = 1 and prefill_ms = 0.0.
 */
TALLY_API int32_t tally_engine_set_prefix(
    tally_engine* handle,
    const char* system_prefix_utf8,
    const char* prefix_hash_utf8,
    tally_prefix_stats* stats_out,
    char** err_out);

/**
 * Generates constrained output for user_suffix_utf8 while reusing the pinned
 * system-prompt KV prefix [0, n_keep).
 *
 * - gbnf_grammar_utf8 may be NULL or empty for unconstrained greedy decoding.
 * - cancel_flag_ptr may be NULL; when non-NULL, setting *cancel_flag_ptr != 0
 *   from another thread/isolate aborts generation promptly.
 * - token_cb may be NULL.
 * - Caller must release result_out via tally_result_free().
 */
TALLY_API int32_t tally_engine_generate(
    tally_engine* handle,
    const char* user_suffix_utf8,
    const char* gbnf_grammar_utf8,
    int32_t max_tokens,
    volatile int32_t* cancel_flag_ptr,
    tally_token_callback token_cb,
    void* user_data,
    tally_generate_result* result_out,
    char** err_out);

/** Clears all KV cache entries and unpins any cached system prefix. */
TALLY_API void tally_engine_clear_kv(tally_engine* handle);

/** Destroys the engine and releases llama_context, llama_model, and buffers. */
TALLY_API void tally_engine_destroy(tally_engine* handle);

/**
 * Returns currently available process/system memory in bytes, or 0 if unknown.
 * - iOS device: os_proc_available_memory()
 * - Android/Linux: MemAvailable from /proc/meminfo
 * - macOS / iOS Simulator: Mach VM free + inactive pages
 */
TALLY_API uint64_t tally_available_memory_bytes(void);

/**
 * Returns a heap-allocated JSON string describing runtime backend capabilities,
 * architecture ABI, Metal/FlashAttn/Q8_0 KV support, thread recommendations,
 * and available memory. Caller must free with tally_free_string().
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
