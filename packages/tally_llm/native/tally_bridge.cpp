#include "tally_bridge.h"
#include "tally_utf8.h"

#include "ggml.h"
#include "llama.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <climits>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#if defined(__APPLE__)
#  include <TargetConditionals.h>
#  include <mach/mach.h>
#  include <sys/resource.h>
#  include <sys/sysctl.h>
#  if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
#    include <os/proc.h>
#  endif
#elif defined(__linux__)
#  include <sys/resource.h>
#  include <unistd.h>
#endif

#ifndef TALLY_LLAMA_CPP_TAG
#  define TALLY_LLAMA_CPP_TAG "b13718"
#endif

namespace {

constexpr uint64_t kDefaultMinAvailableMemoryBytes =
    450ULL * 1024ULL * 1024ULL;
constexpr uint32_t kDefaultContextSize = 2048;
constexpr uint32_t kDefaultBatchSize = 512;
constexpr uint32_t kDefaultUbatchSize = 256;

thread_local int32_t g_last_error_code = TALLY_OK;
std::once_flag g_backend_init_once;
std::atomic<uint64_t> g_global_cancel_epoch{0};
std::atomic<uint64_t> g_next_owner_epoch{1};
std::mutex g_engine_registry_mutex;
std::unordered_map<tally_engine*, uint64_t> g_active_engines;

struct LlamaModelDeleter {
  void operator()(llama_model* m) const noexcept {
    if (m != nullptr) llama_model_free(m);
  }
};

struct LlamaContextDeleter {
  void operator()(llama_context* c) const noexcept {
    if (c != nullptr) llama_free(c);
  }
};

struct LlamaBatchDeleter {
  void operator()(llama_batch_ext* b) const noexcept {
    if (b != nullptr) llama_batch_ext_free(b);
  }
};

struct LlamaSamplerDeleter {
  void operator()(llama_sampler* s) const noexcept {
    if (s != nullptr) llama_sampler_free(s);
  }
};

using UniqueLlamaModel = std::unique_ptr<llama_model, LlamaModelDeleter>;
using UniqueLlamaContext = std::unique_ptr<llama_context, LlamaContextDeleter>;
using UniqueLlamaBatch = std::unique_ptr<llama_batch_ext, LlamaBatchDeleter>;
using UniqueLlamaSampler = std::unique_ptr<llama_sampler, LlamaSamplerDeleter>;

void quiet_llama_log_callback(ggml_log_level level,
                              const char* text,
                              void* /*user_data*/) noexcept {
  if (level >= GGML_LOG_LEVEL_ERROR && text != nullptr) {
    std::fputs(text, stderr);
  }
}

void ensure_backend_initialized() {
  std::call_once(g_backend_init_once, []() {
    llama_log_set(quiet_llama_log_callback, nullptr);
    llama_backend_init();
  });
}

// Pure-C, never-throwing string duplication safe to call inside catch blocks.
char* dup_bytes_nothrow(const char* src, size_t len) noexcept {
  char* out = static_cast<char*>(std::malloc(len + 1));
  if (out == nullptr) return nullptr;
  if (len > 0 && src != nullptr) {
    std::memcpy(out, src, len);
  }
  out[len] = '\0';
  return out;
}

void set_error_cstr(int32_t code,
                    const char* msg,
                    char** err_out) noexcept {
  g_last_error_code = code;
  if (err_out != nullptr) {
    const char* safe =
        (msg != nullptr && msg[0] != '\0') ? msg : "Internal native error";
    *err_out = dup_bytes_nothrow(safe, std::strlen(safe));
  }
}

void clear_error(char** err_out) noexcept {
  g_last_error_code = TALLY_OK;
  if (err_out != nullptr) {
    *err_out = nullptr;
  }
}

struct CancelContext {
  const int32_t* flag_ptr;
  uint64_t start_epoch;
};

inline bool is_cancelled(const CancelContext& cc) noexcept {
  if (cc.flag_ptr != nullptr &&
      __atomic_load_n(cc.flag_ptr, __ATOMIC_ACQUIRE) != 0) {
    return true;
  }
  return g_global_cancel_epoch.load(std::memory_order_acquire) !=
         cc.start_epoch;
}

bool llama_abort_callback_fn(void* user_data) noexcept {
  if (user_data == nullptr) return false;
  return is_cancelled(*static_cast<const CancelContext*>(user_data));
}

struct AbortCallbackGuard {
  llama_context* ctx;
  CancelContext cc;
  explicit AbortCallbackGuard(llama_context* c, CancelContext cancel_ctx) noexcept
      : ctx(c), cc(cancel_ctx) {
    if (ctx != nullptr) {
      llama_set_abort_callback(ctx, llama_abort_callback_fn, &cc);
    }
  }
  ~AbortCallbackGuard() noexcept {
    if (ctx != nullptr) {
      llama_set_abort_callback(ctx, nullptr, nullptr);
    }
  }
};

constexpr bool is_ios_simulator() noexcept {
#if defined(__APPLE__) && defined(TARGET_OS_SIMULATOR) && TARGET_OS_SIMULATOR
  return true;
#else
  return false;
#endif
}

constexpr bool is_ios_device() noexcept {
#if defined(__APPLE__) && defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE && \
    (!defined(TARGET_OS_SIMULATOR) || !TARGET_OS_SIMULATOR)
  return true;
#else
  return false;
#endif
}

// Compile-time check so runtime_info / config_default never initialize Metal
// devices or shader libraries prior to the memory guard.
constexpr bool compiled_with_metal() noexcept {
#if defined(TALLY_HAS_METAL) && TALLY_HAS_METAL
  return !is_ios_simulator();
#else
  return false;
#endif
}

const char* current_arch_abi() noexcept {
#if defined(__aarch64__) || defined(_M_ARM64)
  return "arm64-v8a";
#elif defined(__x86_64__) || defined(_M_X64)
  return "x86_64";
#elif defined(__arm__) || defined(_M_ARM)
  return "armeabi-v7a";
#elif defined(__i386__) || defined(_M_IX86)
  return "x86";
#else
  return "unknown";
#endif
}

int32_t query_performance_cores() noexcept {
#if defined(__APPLE__)
  int32_t p_cores = 0;
  size_t len = sizeof(p_cores);
  if (sysctlbyname("hw.perflevel0.physicalcpu", &p_cores, &len, nullptr, 0) ==
          0 &&
      p_cores > 0) {
    return p_cores;
  }
  int32_t active = 0;
  len = sizeof(active);
  if (sysctlbyname("hw.activecpu", &active, &len, nullptr, 0) == 0 &&
      active > 0) {
    return active;
  }
#elif defined(__linux__)
  long n = sysconf(_SC_NPROCESSORS_ONLN);
  if (n > 0) {
    return static_cast<int32_t>(n);
  }
#endif
  unsigned int hw = std::thread::hardware_concurrency();
  return hw > 0 ? static_cast<int32_t>(hw) : 2;
}

int32_t recommended_decode_threads() noexcept {
#if defined(__APPLE__)
  const int32_t p_cores = query_performance_cores();
  return std::clamp(p_cores, 2, 4);
#else
  const int32_t cores = query_performance_cores();
  return std::clamp(cores / 2, 2, 4);
#endif
}

int32_t recommended_batch_threads() noexcept {
#if defined(__APPLE__)
  const int32_t p_cores = query_performance_cores();
  return std::clamp(p_cores, 2, 4);
#else
  const int32_t cores = query_performance_cores();
  return std::clamp(cores / 2, 2, 6);
#endif
}

int32_t recommended_gpu_layers() noexcept {
  if (is_ios_device() && compiled_with_metal()) {
    return 99;
  }
  return 0;
}

// Pure-C, never-throwing RSS/footprint query safe to call from any path.
uint64_t query_peak_rss_bytes() noexcept {
#if defined(__APPLE__)
  task_vm_info_data_t vm_info{};
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO,
                reinterpret_cast<task_info_t>(&vm_info),
                &count) == KERN_SUCCESS) {
    if (vm_info.phys_footprint > 0) {
      return static_cast<uint64_t>(vm_info.phys_footprint);
    }
  }
  struct rusage usage {};
  if (getrusage(RUSAGE_SELF, &usage) == 0 && usage.ru_maxrss > 0) {
    return static_cast<uint64_t>(usage.ru_maxrss);
  }
  return 0;
#elif defined(__linux__)
  FILE* fp = std::fopen("/proc/self/status", "r");
  if (fp != nullptr) {
    char line[256];
    uint64_t hwm_kb = 0;
    while (std::fgets(line, sizeof(line), fp) != nullptr) {
      if (std::strncmp(line, "VmHWM:", 6) == 0) {
        unsigned long long kb = 0;
        if (std::sscanf(line + 6, " %llu", &kb) == 1) {
          hwm_kb = static_cast<uint64_t>(kb);
          break;
        }
      }
    }
    std::fclose(fp);
    if (hwm_kb > 0) {
      return hwm_kb * 1024ULL;
    }
  }
  struct rusage usage {};
  if (getrusage(RUSAGE_SELF, &usage) == 0 && usage.ru_maxrss > 0) {
    return static_cast<uint64_t>(usage.ru_maxrss) * 1024ULL;
  }
  return 0;
#else
  return 0;
#endif
}

bool contains_nul(const char* ptr, size_t len) noexcept {
  if (ptr == nullptr || len == 0) return false;
  return std::memchr(ptr, '\0', len) != nullptr;
}

bool tokenize_utf8(const llama_vocab* vocab,
                   const char* text,
                   size_t text_len,
                   bool add_special,
                   bool parse_special,
                   std::vector<llama_token>& out_tokens,
                   char** err_out) {
  out_tokens.clear();
  if (text == nullptr || text_len == 0) {
    return true;
  }
  if (text_len > static_cast<size_t>(INT32_MAX)) {
    set_error_cstr(TALLY_ERR_TOKENIZE,
                   "Input prompt exceeds int32 length limit", err_out);
    return false;
  }

  const int32_t len32 = static_cast<int32_t>(text_len);
  const int32_t probe = llama_tokenize(
      vocab, text, len32, nullptr, 0, add_special, parse_special);
  if (probe == INT32_MIN) {
    set_error_cstr(TALLY_ERR_TOKENIZE, "Tokenization overflow", err_out);
    return false;
  }
  const int32_t needed = probe < 0 ? -probe : probe;
  if (needed == 0) {
    return true;
  }

  out_tokens.resize(static_cast<size_t>(needed));
  const int32_t actual = llama_tokenize(
      vocab, text, len32, out_tokens.data(), needed, add_special,
      parse_special);
  if (actual < 0) {
    out_tokens.clear();
    set_error_cstr(TALLY_ERR_TOKENIZE, "llama_tokenize failed", err_out);
    return false;
  }
  out_tokens.resize(static_cast<size_t>(actual));
  return true;
}

int32_t prefill_tokens_chunked(llama_context* ctx,
                               llama_batch_ext* batch,
                               const std::vector<llama_token>& tokens,
                               llama_pos start_pos,
                               bool request_final_logits,
                               const CancelContext& cancel_ctx,
                               bool& out_cancelled,
                               char** err_out) {
  out_cancelled = false;
  if (tokens.empty()) return TALLY_OK;

  const int32_t batch_cap =
      std::max<int32_t>(1, static_cast<int32_t>(llama_n_batch(ctx)));
  const size_t total = tokens.size();
  size_t offset = 0;

  while (offset < total) {
    if (is_cancelled(cancel_ctx)) {
      out_cancelled = true;
      return TALLY_OK;
    }

    const int32_t chunk = static_cast<int32_t>(
        std::min<size_t>(static_cast<size_t>(batch_cap), total - offset));
    llama_batch_ext_clear(batch);
    for (int32_t i = 0; i < chunk; ++i) {
      const int32_t idx =
          llama_batch_ext_add_token(batch, 0, tokens[offset + i]);
      if (idx < 0) {
        set_error_cstr(TALLY_ERR_DECODE, "llama_batch_ext_add_token failed",
                       err_out);
        return TALLY_ERR_DECODE;
      }
      const llama_pos pos = start_pos + static_cast<llama_pos>(offset) + i;
      llama_batch_ext_set_pos(batch, idx, &pos);
    }

    const bool is_last_chunk = (offset + static_cast<size_t>(chunk) == total);
    if (request_final_logits && is_last_chunk) {
      llama_batch_ext_set_output_logits(batch, chunk - 1, true);
    }

    const int32_t rc = llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch);
    if (rc == 2 || is_cancelled(cancel_ctx)) {
      out_cancelled = true;
      return TALLY_OK;
    }
    if (rc != 0) {
      char buf[96];
      std::snprintf(buf, sizeof(buf),
                    "llama_process prefill failed with code %d", rc);
      set_error_cstr(TALLY_ERR_DECODE, buf, err_out);
      return TALLY_ERR_DECODE;
    }

    offset += static_cast<size_t>(chunk);
  }
  return TALLY_OK;
}

bool populate_result_strings(tally_generate_result* result_out,
                             const std::string& text,
                             const std::string& backend_name,
                             char** err_out) noexcept {
  char* text_copy = dup_bytes_nothrow(text.data(), text.size());
  char* backend_copy =
      dup_bytes_nothrow(backend_name.data(), backend_name.size());
  if (text_copy == nullptr || backend_copy == nullptr) {
    std::free(text_copy);
    std::free(backend_copy);
    tally_result_free(result_out);
    set_error_cstr(TALLY_ERR_INTERNAL,
                   "Out of memory allocating generation result strings",
                   err_out);
    return false;
  }
  result_out->text = text_copy;
  result_out->text_len = static_cast<uint64_t>(text.size());
  result_out->backend_name = backend_copy;
  return true;
}

}  // namespace

struct tally_engine {
  UniqueLlamaModel model;
  UniqueLlamaContext ctx;
  const llama_vocab* vocab = nullptr;
  std::string backend_name = "cpu";
  std::string prefix_hash;
  std::vector<llama_token> cached_prefix_tokens;
  int32_t n_keep = 0;
  uint32_t n_ctx = kDefaultContextSize;
  int32_t n_gpu_layers = 0;
};

extern "C" {

int32_t tally_abi_version(void) { return TALLY_BRIDGE_ABI_VERSION; }

int32_t tally_last_error_code(void) { return g_last_error_code; }

void tally_cancel_flag_set(int32_t* flag, int32_t value) {
  if (flag == nullptr) return;
  __atomic_store_n(flag, value, __ATOMIC_RELEASE);
}

int32_t tally_cancel_flag_get(const int32_t* flag) {
  if (flag == nullptr) return 0;
  return __atomic_load_n(flag, __ATOMIC_ACQUIRE);
}

void tally_signal_global_cancel(void) {
  g_global_cancel_epoch.fetch_add(1, std::memory_order_release);
}

tally_config tally_config_default(void) {
  tally_config cfg{};
  cfg.model_path = nullptr;
  cfg.n_ctx = kDefaultContextSize;
  cfg.n_batch = kDefaultBatchSize;
  cfg.n_ubatch = kDefaultUbatchSize;
  cfg.n_threads = recommended_decode_threads();
  cfg.n_threads_batch = recommended_batch_threads();
  cfg.n_gpu_layers = recommended_gpu_layers();
  cfg.kv_cache_q8 = 1;
  cfg.flash_attn = 1;
  cfg.use_mmap = 1;
  cfg.reserved0 = 0;
  cfg.min_available_memory_bytes = kDefaultMinAvailableMemoryBytes;
  return cfg;
}

int32_t tally_query_available_memory(uint64_t* bytes_out) {
  if (bytes_out != nullptr) {
    *bytes_out = 0;
  }
#if defined(TALLY_ENABLE_TEST_HOOKS)
  const char* override_env = std::getenv("TALLY_TEST_AVAILABLE_MEMORY_BYTES");
  if (override_env != nullptr && override_env[0] != '\0') {
    if (std::strcmp(override_env, "unknown") == 0) {
      return 0;
    }
    char* end = nullptr;
    unsigned long long parsed = std::strtoull(override_env, &end, 10);
    if (end != override_env && *end == '\0') {
      if (bytes_out != nullptr) {
        *bytes_out = static_cast<uint64_t>(parsed);
      }
      return 1;
    }
  }
#endif
#if defined(__APPLE__) && defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE && \
    (!defined(TARGET_OS_SIMULATOR) || !TARGET_OS_SIMULATOR)
  // Note: os_proc_available_memory() legitimately returns 0 when the process
  // has exceeded its memory headroom; returning known=1 ensures the memory
  // guard rejects model loads under severe Jetsam pressure.
  if (bytes_out != nullptr) {
    *bytes_out = static_cast<uint64_t>(os_proc_available_memory());
  }
  return 1;
#elif defined(__APPLE__)
  vm_size_t page_size = 0;
  if (host_page_size(mach_host_self(), &page_size) != KERN_SUCCESS) {
    return 0;
  }
  vm_statistics64_data_t vm_stats{};
  mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
  if (host_statistics64(mach_host_self(), HOST_VM_INFO64,
                        reinterpret_cast<host_info64_t>(&vm_stats),
                        &count) != KERN_SUCCESS) {
    return 0;
  }
  const uint64_t available_pages =
      static_cast<uint64_t>(vm_stats.free_count) +
      static_cast<uint64_t>(vm_stats.inactive_count) +
      static_cast<uint64_t>(vm_stats.purgeable_count);
  if (bytes_out != nullptr) {
    *bytes_out = available_pages * static_cast<uint64_t>(page_size);
  }
  return 1;
#elif defined(__linux__)
  FILE* fp = std::fopen("/proc/meminfo", "r");
  if (fp == nullptr) {
    return 0;
  }
  char line[256];
  bool found_avail = false;
  bool found_free = false;
  uint64_t mem_avail_kb = 0;
  uint64_t mem_free_kb = 0;
  while (std::fgets(line, sizeof(line), fp) != nullptr) {
    unsigned long long kb = 0;
    if (std::strncmp(line, "MemAvailable:", 13) == 0 &&
        std::sscanf(line + 13, " %llu", &kb) == 1) {
      mem_avail_kb = static_cast<uint64_t>(kb);
      found_avail = true;
      break;
    }
    if (std::strncmp(line, "MemFree:", 8) == 0 &&
        std::sscanf(line + 8, " %llu", &kb) == 1) {
      mem_free_kb = static_cast<uint64_t>(kb);
      found_free = true;
    }
  }
  std::fclose(fp);
  if (found_avail) {
    if (bytes_out != nullptr) *bytes_out = mem_avail_kb * 1024ULL;
    return 1;
  }
  if (found_free) {
    if (bytes_out != nullptr) *bytes_out = mem_free_kb * 1024ULL;
    return 1;
  }
  return 0;
#else
  return 0;
#endif
}

uint64_t tally_available_memory_bytes(void) {
  uint64_t bytes = 0;
  return tally_query_available_memory(&bytes) ? bytes : 0;
}

char* tally_runtime_info(void) {
  try {
    const bool metal = compiled_with_metal();
    const char* backend = metal ? "metal" : "cpu";
    uint64_t avail = 0;
    const bool avail_known = (tally_query_available_memory(&avail) != 0);
    char buf[512];
    const int n = std::snprintf(
        buf, sizeof(buf),
        "{\"abi_version\":%d,"
        "\"backend_name\":\"%s\","
        "\"arch_abi\":\"%s\","
        "\"metal_supported\":%s,"
        "\"flash_attn_supported\":true,"
        "\"kv_q8_supported\":true,"
        "\"is_simulator\":%s,"
        "\"available_memory_known\":%s,"
        "\"available_memory_bytes\":%llu,"
        "\"recommended_threads\":%d,"
        "\"recommended_threads_batch\":%d,"
        "\"recommended_gpu_layers\":%d,"
        "\"llama_cpp_tag\":\"%s\"}",
        TALLY_BRIDGE_ABI_VERSION, backend, current_arch_abi(),
        metal ? "true" : "false", is_ios_simulator() ? "true" : "false",
        avail_known ? "true" : "false",
        static_cast<unsigned long long>(avail), recommended_decode_threads(),
        recommended_batch_threads(), recommended_gpu_layers(),
        TALLY_LLAMA_CPP_TAG);
    if (n <= 0 || static_cast<size_t>(n) >= sizeof(buf)) {
      return nullptr;
    }
    return dup_bytes_nothrow(buf, static_cast<size_t>(n));
  } catch (...) {
    return nullptr;
  }
}

uint64_t tally_alloc_owner_epoch(void) {
  uint64_t epoch = g_next_owner_epoch.fetch_add(1, std::memory_order_relaxed);
  if (epoch == 0) {
    // Skip 0 on 64-bit wraparound; 0 is reserved for unowned direct handles.
    epoch = g_next_owner_epoch.fetch_add(1, std::memory_order_relaxed);
  }
  return epoch;
}

tally_engine* tally_engine_create(const tally_config* cfg, char** err_out) {
  return tally_engine_create_with_owner(cfg, 0ULL, err_out);
}

tally_engine* tally_engine_create_with_owner(const tally_config* cfg,
                                             uint64_t owner_epoch,
                                             char** err_out) {
  clear_error(err_out);
  try {
    if (cfg == nullptr || cfg->model_path == nullptr ||
        cfg->model_path[0] == '\0') {
      set_error_cstr(TALLY_ERR_INVALID_ARG,
                     "tally_engine_create requires a non-empty model_path",
                     err_out);
      return nullptr;
    }

    // Perform lightweight OS memory guard BEFORE initializing llama/Metal
    // backends or shader libraries. When min_available_memory_bytes > 0, both
    // a real 0 reading (e.g. iOS over Jetsam limit) and an unreadable memory
    // probe fail closed with TALLY_ERR_INSUFFICIENT_MEMORY.
    const uint64_t min_mem = cfg->min_available_memory_bytes;
    if (min_mem > 0) {
      uint64_t avail = 0;
      const int32_t known = tally_query_available_memory(&avail);
      if (!known || avail < min_mem) {
        char buf[160];
        if (!known) {
          std::snprintf(buf, sizeof(buf),
                        "Unable to determine available memory (required=%llu "
                        "bytes)",
                        static_cast<unsigned long long>(min_mem));
        } else {
          std::snprintf(buf, sizeof(buf),
                        "Insufficient available memory: available=%llu bytes, "
                        "required=%llu bytes",
                        static_cast<unsigned long long>(avail),
                        static_cast<unsigned long long>(min_mem));
        }
        set_error_cstr(TALLY_ERR_INSUFFICIENT_MEMORY, buf, err_out);
        return nullptr;
      }
    }

    ensure_backend_initialized();

    const bool metal_ok = compiled_with_metal() && llama_supports_gpu_offload();
    int32_t ngl = cfg->n_gpu_layers;
    if (ngl < 0) {
      ngl = recommended_gpu_layers();
    }
    if (is_ios_simulator() || !metal_ok) {
      ngl = 0;
    }

    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = ngl;
    mparams.load_mode =
        cfg->use_mmap ? LLAMA_LOAD_MODE_MMAP : LLAMA_LOAD_MODE_NONE;

    UniqueLlamaModel model(llama_model_load_from_file(cfg->model_path, mparams));
    if (!model) {
      char safe_path[181];
      tally_utf8::sanitize_utf8_prefix(cfg->model_path, 180, safe_path,
                                       sizeof(safe_path));
      char buf[256];
      std::snprintf(buf, sizeof(buf), "Failed to load GGUF model: %s",
                    safe_path);
      set_error_cstr(TALLY_ERR_MODEL_LOAD, buf, err_out);
      return nullptr;
    }

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = cfg->n_ctx > 0 ? cfg->n_ctx : kDefaultContextSize;
    cparams.n_batch = cfg->n_batch > 0 ? cfg->n_batch : kDefaultBatchSize;
    cparams.n_ubatch = cfg->n_ubatch > 0 ? cfg->n_ubatch : kDefaultUbatchSize;
    if (cparams.n_ubatch > cparams.n_batch) {
      cparams.n_ubatch = cparams.n_batch;
    }
    cparams.n_seq_max = 1;
    cparams.n_threads =
        cfg->n_threads > 0 ? cfg->n_threads : recommended_decode_threads();
    cparams.n_threads_batch = cfg->n_threads_batch > 0
                                  ? cfg->n_threads_batch
                                  : recommended_batch_threads();
    cparams.flash_attn_type = cfg->flash_attn ? LLAMA_FLASH_ATTN_TYPE_ENABLED
                                              : LLAMA_FLASH_ATTN_TYPE_DISABLED;
    cparams.type_k = cfg->kv_cache_q8 ? GGML_TYPE_Q8_0 : GGML_TYPE_F16;
    cparams.type_v = cfg->kv_cache_q8 ? GGML_TYPE_Q8_0 : GGML_TYPE_F16;
    cparams.offload_kqv = (ngl > 0);
    cparams.op_offload = (ngl > 0);
    cparams.no_perf = true;

    UniqueLlamaContext ctx(llama_init_from_model(model.get(), cparams));
    if (!ctx) {
      set_error_cstr(TALLY_ERR_CONTEXT_INIT,
                     "Failed to initialize llama_context", err_out);
      return nullptr;
    }

    std::unique_ptr<tally_engine> engine(new (std::nothrow) tally_engine());
    if (!engine) {
      set_error_cstr(TALLY_ERR_INTERNAL,
                     "Out of memory allocating tally_engine", err_out);
      return nullptr;
    }

    engine->vocab = llama_model_get_vocab(model.get());
    engine->n_ctx = llama_n_ctx(ctx.get());
    engine->n_gpu_layers = ngl;
    engine->backend_name = (ngl > 0 && metal_ok) ? "metal" : "cpu";
    engine->model = std::move(model);
    engine->ctx = std::move(ctx);
    tally_engine* raw = engine.get();
    {
      std::lock_guard<std::mutex> lock(g_engine_registry_mutex);
      g_active_engines.emplace(raw, owner_epoch);
    }
    return engine.release();
  } catch (const std::exception& ex) {
    set_error_cstr(TALLY_ERR_INTERNAL, ex.what(), err_out);
    return nullptr;
  } catch (...) {
    set_error_cstr(TALLY_ERR_INTERNAL,
                   "Unknown C++ error in tally_engine_create", err_out);
    return nullptr;
  }
}

int32_t tally_engine_set_prefix(tally_engine* handle,
                                const char* system_prefix_utf8,
                                size_t system_prefix_len,
                                const char* prefix_hash_utf8,
                                size_t prefix_hash_len,
                                int32_t* cancel_flag_ptr,
                                tally_prefix_stats* stats_out,
                                char** err_out) {
  clear_error(err_out);
  if (stats_out != nullptr) {
    *stats_out = tally_prefix_stats{};
  }
  try {
    if (handle == nullptr || !handle->ctx || handle->vocab == nullptr ||
        (system_prefix_len > 0 && system_prefix_utf8 == nullptr) ||
        (prefix_hash_len > 0 && prefix_hash_utf8 == nullptr)) {
      set_error_cstr(TALLY_ERR_INVALID_ARG,
                     "tally_engine_set_prefix requires valid handle and buffers",
                     err_out);
      return TALLY_ERR_INVALID_ARG;
    }
    if (contains_nul(system_prefix_utf8, system_prefix_len) ||
        contains_nul(prefix_hash_utf8, prefix_hash_len)) {
      set_error_cstr(TALLY_ERR_INVALID_ARG,
                     "tally_engine_set_prefix rejects embedded NUL bytes",
                     err_out);
      return TALLY_ERR_INVALID_ARG;
    }

    const std::string incoming_hash =
        (prefix_hash_utf8 != nullptr && prefix_hash_len > 0)
            ? std::string(prefix_hash_utf8, prefix_hash_len)
            : std::string();

    if (!incoming_hash.empty() && handle->n_keep > 0 &&
        handle->prefix_hash == incoming_hash) {
      if (stats_out != nullptr) {
        stats_out->prompt_tokens = handle->n_keep;
        stats_out->cache_hit = 1;
        stats_out->cancelled = 0;
        stats_out->prefill_ms = 0.0;
      }
      return TALLY_OK;
    }

    const CancelContext cancel_ctx{
        cancel_flag_ptr,
        g_global_cancel_epoch.load(std::memory_order_acquire)};

    if (is_cancelled(cancel_ctx)) {
      if (stats_out != nullptr) {
        stats_out->cancelled = 1;
      }
      set_error_cstr(TALLY_ERR_CANCELLED, "Prefix prefill cancelled", err_out);
      return TALLY_ERR_CANCELLED;
    }

    const auto t0 = std::chrono::steady_clock::now();

    // Invalidate existing KV prefix state before prefilling a new prefix so
    // any failure or cancellation leaves the engine cleanly unpinned.
    llama_memory_clear(llama_get_memory(handle->ctx.get()), true);
    handle->n_keep = 0;
    handle->prefix_hash.clear();
    handle->cached_prefix_tokens.clear();

    if (system_prefix_len == 0) {
      return TALLY_OK;
    }

    std::vector<llama_token> prefix_tokens;
    if (!tokenize_utf8(handle->vocab, system_prefix_utf8, system_prefix_len,
                       /*add_special=*/true, /*parse_special=*/true,
                       prefix_tokens, err_out)) {
      return g_last_error_code;
    }

    if (prefix_tokens.size() >= handle->n_ctx) {
      set_error_cstr(TALLY_ERR_CONTEXT_OVERFLOW,
                     "System prefix exceeds context window", err_out);
      return TALLY_ERR_CONTEXT_OVERFLOW;
    }

    if (!prefix_tokens.empty()) {
      AbortCallbackGuard abort_guard(handle->ctx.get(), cancel_ctx);
      UniqueLlamaBatch batch(llama_batch_ext_init(handle->ctx.get()));
      if (!batch) {
        set_error_cstr(TALLY_ERR_INTERNAL, "llama_batch_ext_init failed",
                       err_out);
        return TALLY_ERR_INTERNAL;
      }
      bool cancelled = false;
      const int32_t rc = prefill_tokens_chunked(
          handle->ctx.get(), batch.get(), prefix_tokens, /*start_pos=*/0,
          /*request_final_logits=*/true, cancel_ctx, cancelled, err_out);
      if (rc != TALLY_OK) {
        llama_memory_clear(llama_get_memory(handle->ctx.get()), true);
        return rc;
      }
      if (cancelled) {
        llama_memory_clear(llama_get_memory(handle->ctx.get()), true);
        if (stats_out != nullptr) {
          stats_out->cancelled = 1;
        }
        set_error_cstr(TALLY_ERR_CANCELLED, "Prefix prefill cancelled",
                       err_out);
        return TALLY_ERR_CANCELLED;
      }
    }

    const auto t1 = std::chrono::steady_clock::now();
    const double elapsed_ms =
        std::chrono::duration<double, std::milli>(t1 - t0).count();

    handle->n_keep = static_cast<int32_t>(prefix_tokens.size());
    handle->prefix_hash = incoming_hash;
    handle->cached_prefix_tokens = std::move(prefix_tokens);

    if (stats_out != nullptr) {
      stats_out->prompt_tokens = handle->n_keep;
      stats_out->cache_hit = 0;
      stats_out->cancelled = 0;
      stats_out->prefill_ms = elapsed_ms;
    }
    return TALLY_OK;
  } catch (const std::exception& ex) {
    if (handle != nullptr && handle->ctx) {
      llama_memory_clear(llama_get_memory(handle->ctx.get()), true);
      handle->n_keep = 0;
      handle->prefix_hash.clear();
      handle->cached_prefix_tokens.clear();
    }
    set_error_cstr(TALLY_ERR_INTERNAL, ex.what(), err_out);
    return TALLY_ERR_INTERNAL;
  } catch (...) {
    if (handle != nullptr && handle->ctx) {
      llama_memory_clear(llama_get_memory(handle->ctx.get()), true);
      handle->n_keep = 0;
      handle->prefix_hash.clear();
      handle->cached_prefix_tokens.clear();
    }
    set_error_cstr(TALLY_ERR_INTERNAL,
                   "Unknown C++ error in tally_engine_set_prefix", err_out);
    return TALLY_ERR_INTERNAL;
  }
}

int32_t tally_engine_generate(tally_engine* handle,
                              const char* user_suffix_utf8,
                              size_t user_suffix_len,
                              const char* gbnf_grammar_utf8,
                              size_t gbnf_grammar_len,
                              int32_t max_tokens,
                              int32_t* cancel_flag_ptr,
                              tally_token_callback token_cb,
                              void* user_data,
                              tally_generate_result* result_out,
                              char** err_out) {
  clear_error(err_out);
  if (result_out != nullptr) {
    *result_out = tally_generate_result{};
  }
  try {
    if (handle == nullptr || !handle->ctx || handle->vocab == nullptr ||
        user_suffix_utf8 == nullptr || user_suffix_len == 0 ||
        result_out == nullptr ||
        (gbnf_grammar_len > 0 && gbnf_grammar_utf8 == nullptr)) {
      set_error_cstr(TALLY_ERR_INVALID_ARG,
                     "tally_engine_generate requires valid handle, non-empty "
                     "user_suffix, and result_out",
                     err_out);
      return TALLY_ERR_INVALID_ARG;
    }
    if (contains_nul(user_suffix_utf8, user_suffix_len) ||
        contains_nul(gbnf_grammar_utf8, gbnf_grammar_len)) {
      set_error_cstr(TALLY_ERR_INVALID_ARG,
                     "tally_engine_generate rejects embedded NUL bytes",
                     err_out);
      return TALLY_ERR_INVALID_ARG;
    }

    const int32_t token_budget = max_tokens > 0 ? max_tokens : 512;
    const auto t_start = std::chrono::steady_clock::now();
    const CancelContext cancel_ctx{
        cancel_flag_ptr,
        g_global_cancel_epoch.load(std::memory_order_acquire)};

    AbortCallbackGuard abort_guard(handle->ctx.get(), cancel_ctx);

    llama_memory_t mem = llama_get_memory(handle->ctx.get());
    UniqueLlamaBatch batch(llama_batch_ext_init(handle->ctx.get()));
    if (!batch) {
      set_error_cstr(TALLY_ERR_INTERNAL, "llama_batch_ext_init failed",
                     err_out);
      return TALLY_ERR_INTERNAL;
    }

    std::vector<llama_token> suffix_tokens;
    if (!tokenize_utf8(handle->vocab, user_suffix_utf8, user_suffix_len,
                       /*add_special=*/(handle->n_keep == 0),
                       /*parse_special=*/true, suffix_tokens, err_out)) {
      return g_last_error_code;
    }
    if (suffix_tokens.empty()) {
      set_error_cstr(TALLY_ERR_INVALID_ARG,
                     "user_suffix tokenized to zero tokens", err_out);
      return TALLY_ERR_INVALID_ARG;
    }

    const int32_t total_prompt_tokens =
        handle->n_keep + static_cast<int32_t>(suffix_tokens.size());
    if (static_cast<uint32_t>(total_prompt_tokens) >= handle->n_ctx) {
      char buf[128];
      std::snprintf(buf, sizeof(buf),
                    "Prompt exceeds context window (%d >= %u)",
                    total_prompt_tokens, handle->n_ctx);
      set_error_cstr(TALLY_ERR_CONTEXT_OVERFLOW, buf, err_out);
      return TALLY_ERR_CONTEXT_OVERFLOW;
    }

    int32_t cached_prefix_tokens = handle->n_keep;
    if (handle->n_keep > 0) {
      if (!llama_memory_seq_rm(mem, 0, handle->n_keep, -1)) {
        llama_memory_clear(mem, true);
        cached_prefix_tokens = 0;
        if (!handle->cached_prefix_tokens.empty()) {
          bool cancelled = false;
          const int32_t rc = prefill_tokens_chunked(
              handle->ctx.get(), batch.get(), handle->cached_prefix_tokens, 0,
              /*request_final_logits=*/false, cancel_ctx, cancelled,
              err_out);
          if (rc != TALLY_OK) return rc;
          if (cancelled) {
            if (!populate_result_strings(result_out, "", handle->backend_name,
                                         err_out)) {
              return TALLY_ERR_INTERNAL;
            }
            result_out->prompt_tokens = total_prompt_tokens;
            result_out->cached_prefix_tokens = 0;
            result_out->cancelled = 1;
            result_out->stop_reason = TALLY_STOP_CANCELLED;
            result_out->peak_rss_bytes = query_peak_rss_bytes();
            return TALLY_OK;
          }
        }
      }
    } else {
      llama_memory_clear(mem, true);
    }

    // Build deterministic sampler chain BEFORE prefill so invalid GBNF fails
    // fast without wasting prefill compute.
    llama_sampler_chain_params sparams = llama_sampler_chain_default_params();
    sparams.no_perf = true;
    UniqueLlamaSampler sampler(llama_sampler_chain_init(sparams));
    if (!sampler) {
      set_error_cstr(TALLY_ERR_INTERNAL, "llama_sampler_chain_init failed",
                     err_out);
      return TALLY_ERR_INTERNAL;
    }

    if (gbnf_grammar_utf8 != nullptr && gbnf_grammar_len > 0) {
      std::string grammar_copy(gbnf_grammar_utf8, gbnf_grammar_len);
      UniqueLlamaSampler grammar(llama_sampler_init_grammar(
          handle->vocab, grammar_copy.c_str(), "root"));
      if (!grammar) {
        set_error_cstr(TALLY_ERR_GRAMMAR, "Failed to compile GBNF grammar",
                       err_out);
        return TALLY_ERR_GRAMMAR;
      }
      llama_sampler_chain_add(sampler.get(), grammar.get());
      grammar.release();
    }
    {
      UniqueLlamaSampler greedy(llama_sampler_init_greedy());
      if (!greedy) {
        set_error_cstr(TALLY_ERR_INTERNAL, "llama_sampler_init_greedy failed",
                       err_out);
        return TALLY_ERR_INTERNAL;
      }
      llama_sampler_chain_add(sampler.get(), greedy.get());
      greedy.release();
    }

    bool cancelled = false;
    {
      const int32_t rc = prefill_tokens_chunked(
          handle->ctx.get(), batch.get(), suffix_tokens, handle->n_keep,
          /*request_final_logits=*/true, cancel_ctx, cancelled, err_out);
      if (rc != TALLY_OK) return rc;
      if (cancelled) {
        if (!populate_result_strings(result_out, "", handle->backend_name,
                                     err_out)) {
          return TALLY_ERR_INTERNAL;
        }
        result_out->prompt_tokens = total_prompt_tokens;
        result_out->cached_prefix_tokens = cached_prefix_tokens;
        result_out->cancelled = 1;
        result_out->stop_reason = TALLY_STOP_CANCELLED;
        result_out->peak_rss_bytes = query_peak_rss_bytes();
        return TALLY_OK;
      }
    }

    const auto t_prefill_end = std::chrono::steady_clock::now();
    const double prefill_ms =
        std::chrono::duration<double, std::milli>(t_prefill_end - t_start)
            .count();

    std::string generated_utf8;
    std::string pending_utf8;
    std::string flushed_utf8;
    std::vector<char> piece_buf(256);

    int32_t cur_pos = total_prompt_tokens;
    int32_t generated_tokens = 0;
    double ttft_ms = prefill_ms;
    bool got_first_token = false;
    tally_stop_reason stop_reason = TALLY_STOP_MAX_TOKENS;

    const int32_t ctx_remaining =
        static_cast<int32_t>(handle->n_ctx) - cur_pos;
    const int32_t max_new_tokens = std::min<int32_t>(token_budget, ctx_remaining);
    const bool limited_by_context = (ctx_remaining <= token_budget);

    for (int32_t step = 0; step < max_new_tokens; ++step) {
      if (is_cancelled(cancel_ctx)) {
        cancelled = true;
        stop_reason = TALLY_STOP_CANCELLED;
        break;
      }

      const llama_token tok =
          llama_sampler_sample(sampler.get(), handle->ctx.get(), -1);
      if (!got_first_token) {
        got_first_token = true;
        const auto t_first = std::chrono::steady_clock::now();
        ttft_ms =
            std::chrono::duration<double, std::milli>(t_first - t_start)
                .count();
      }

      if (llama_vocab_is_eog(handle->vocab, tok)) {
        stop_reason = TALLY_STOP_EOG;
        break;
      }

      int32_t piece_len = llama_token_to_piece(
          handle->vocab, tok, piece_buf.data(),
          static_cast<int32_t>(piece_buf.size()), 0, false);
      if (piece_len < 0) {
        piece_buf.resize(static_cast<size_t>(-piece_len) + 1);
        piece_len = llama_token_to_piece(
            handle->vocab, tok, piece_buf.data(),
            static_cast<int32_t>(piece_buf.size()), 0, false);
      }
      if (piece_len > 0) {
        pending_utf8.append(piece_buf.data(), static_cast<size_t>(piece_len));
        tally_utf8::flush_streaming_utf8(pending_utf8, flushed_utf8,
                                         /*is_final=*/false);
        if (!flushed_utf8.empty()) {
          generated_utf8.append(flushed_utf8);
          if (token_cb != nullptr) {
            token_cb(flushed_utf8.data(), flushed_utf8.size(), user_data);
          }
        }
      }

      ++generated_tokens;

      if (is_cancelled(cancel_ctx)) {
        cancelled = true;
        stop_reason = TALLY_STOP_CANCELLED;
        break;
      }

      if (step + 1 >= max_new_tokens) {
        // Distinguish hitting the requested token budget from running out of
        // n_ctx slots before EOG.
        stop_reason = limited_by_context ? TALLY_STOP_CONTEXT_FULL
                                         : TALLY_STOP_MAX_TOKENS;
        break;
      }

      llama_batch_ext_clear(batch.get());
      const int32_t idx = llama_batch_ext_add_token(batch.get(), 0, tok);
      if (idx < 0) {
        set_error_cstr(TALLY_ERR_DECODE, "llama_batch_ext_add_token failed",
                       err_out);
        return TALLY_ERR_DECODE;
      }
      const llama_pos pos = cur_pos++;
      llama_batch_ext_set_pos(batch.get(), idx, &pos);
      llama_batch_ext_set_output_logits(batch.get(), idx, true);

      const int32_t rc = llama_process(handle->ctx.get(),
                                       LLAMA_PROCESS_TYPE_DECODE, batch.get());
      if (rc == 2 || is_cancelled(cancel_ctx)) {
        cancelled = true;
        stop_reason = TALLY_STOP_CANCELLED;
        break;
      }
      if (rc != 0) {
        char buf[96];
        std::snprintf(buf, sizeof(buf),
                      "llama_process decode failed with code %d", rc);
        set_error_cstr(TALLY_ERR_DECODE, buf, err_out);
        return TALLY_ERR_DECODE;
      }
    }

    if (!pending_utf8.empty()) {
      tally_utf8::flush_streaming_utf8(pending_utf8, flushed_utf8,
                                       /*is_final=*/true);
      if (!flushed_utf8.empty()) {
        generated_utf8.append(flushed_utf8);
        if (token_cb != nullptr && !cancelled) {
          token_cb(flushed_utf8.data(), flushed_utf8.size(), user_data);
        }
      }
    }

    const auto t_end = std::chrono::steady_clock::now();
    const double decode_ms =
        std::chrono::duration<double, std::milli>(t_end - t_prefill_end)
            .count();

    if (!populate_result_strings(result_out, generated_utf8,
                                 handle->backend_name, err_out)) {
      return TALLY_ERR_INTERNAL;
    }
    result_out->ttft_ms = ttft_ms;
    result_out->prefill_ms = prefill_ms;
    result_out->decode_ms = decode_ms;
    result_out->prompt_tokens = total_prompt_tokens;
    result_out->cached_prefix_tokens = cached_prefix_tokens;
    result_out->generated_tokens = generated_tokens;
    result_out->cancelled = cancelled ? 1 : 0;
    result_out->stop_reason = static_cast<int32_t>(stop_reason);
    result_out->peak_rss_bytes = query_peak_rss_bytes();
    return TALLY_OK;
  } catch (const std::exception& ex) {
    tally_result_free(result_out);
    set_error_cstr(TALLY_ERR_INTERNAL, ex.what(), err_out);
    return TALLY_ERR_INTERNAL;
  } catch (...) {
    tally_result_free(result_out);
    set_error_cstr(TALLY_ERR_INTERNAL,
                   "Unknown C++ error in tally_engine_generate", err_out);
    return TALLY_ERR_INTERNAL;
  }
}

void tally_engine_clear_kv(tally_engine* handle) {
  if (handle == nullptr) return;
  try {
    if (handle->ctx) {
      llama_memory_clear(llama_get_memory(handle->ctx.get()), true);
    }
    handle->n_keep = 0;
    handle->prefix_hash.clear();
    handle->cached_prefix_tokens.clear();
  } catch (...) {
  }
}

void tally_engine_destroy(tally_engine* handle) {
  if (handle == nullptr) return;
  try {
    bool owned = false;
    {
      std::lock_guard<std::mutex> lock(g_engine_registry_mutex);
      auto it = g_active_engines.find(handle);
      if (it != g_active_engines.end()) {
        g_active_engines.erase(it);
        owned = true;
      }
    }
    if (owned) {
      delete handle;
    }
  } catch (...) {
  }
}

void tally_engine_bind_owner_epoch(tally_engine* handle, uint64_t owner_epoch) {
  if (handle == nullptr) return;
  try {
    std::lock_guard<std::mutex> lock(g_engine_registry_mutex);
    auto it = g_active_engines.find(handle);
    if (it != g_active_engines.end()) {
      it->second = owner_epoch;
    }
  } catch (...) {
  }
}

int32_t tally_engine_destroy_for_epoch(uint64_t owner_epoch) {
  if (owner_epoch == 0) return -1;
  try {
    int32_t destroyed = 0;
    while (true) {
      tally_engine* target = nullptr;
      {
        std::lock_guard<std::mutex> lock(g_engine_registry_mutex);
        for (auto it = g_active_engines.begin();
             it != g_active_engines.end(); ++it) {
          if (it->second == owner_epoch) {
            target = it->first;
            g_active_engines.erase(it);
            break;
          }
        }
      }
      if (target == nullptr) {
        break;
      }
      delete target;
      ++destroyed;
    }
    return destroyed;
  } catch (...) {
    return -1;
  }
}

int32_t tally_active_engine_count(void) {
  try {
    std::lock_guard<std::mutex> lock(g_engine_registry_mutex);
    return static_cast<int32_t>(g_active_engines.size());
  } catch (...) {
    return -1;
  }
}

void tally_free_string(char* str) {
  if (str != nullptr) {
    std::free(str);
  }
}

void tally_result_free(tally_generate_result* result) {
  if (result == nullptr) return;
  if (result->text != nullptr) {
    std::free(result->text);
  }
  if (result->backend_name != nullptr) {
    std::free(result->backend_name);
  }
  std::memset(result, 0, sizeof(*result));
}

}  // extern "C"
