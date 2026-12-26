#include "tally_bridge.h"

#include "ggml.h"
#include "llama.h"

#include <algorithm>
#include <chrono>
#include <climits>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <mutex>
#include <new>
#include <sstream>
#include <string>
#include <thread>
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

void quiet_llama_log_callback(ggml_log_level level,
                              const char* text,
                              void* /*user_data*/) {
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

char* dup_cstr(const std::string& s) {
  char* out = static_cast<char*>(std::malloc(s.size() + 1));
  if (!out) return nullptr;
  if (!s.empty()) {
    std::memcpy(out, s.data(), s.size());
  }
  out[s.size()] = '\0';
  return out;
}

void set_error(int32_t code, const std::string& msg, char** err_out) {
  g_last_error_code = code;
  if (err_out != nullptr) {
    *err_out = dup_cstr(msg);
  }
}

void clear_error(char** err_out) {
  g_last_error_code = TALLY_OK;
  if (err_out != nullptr) {
    *err_out = nullptr;
  }
}

inline bool is_cancelled(volatile int32_t* cancel_flag_ptr) noexcept {
  if (cancel_flag_ptr == nullptr) return false;
  return __atomic_load_n(cancel_flag_ptr, __ATOMIC_ACQUIRE) != 0;
}

bool llama_abort_callback_fn(void* user_data) {
  auto* cancel_ptr = static_cast<volatile int32_t*>(user_data);
  return is_cancelled(cancel_ptr);
}

struct AbortCallbackGuard {
  llama_context* ctx;
  explicit AbortCallbackGuard(llama_context* c, volatile int32_t* flag_ptr)
      : ctx(c) {
    if (ctx != nullptr && flag_ptr != nullptr) {
      llama_set_abort_callback(
          ctx, llama_abort_callback_fn,
          const_cast<int32_t*>(reinterpret_cast<volatile int32_t*>(flag_ptr)));
    }
  }
  ~AbortCallbackGuard() {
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
  // Prefer Apple Silicon performance cores (2 on A-series iPhones, up to 4 on
  // M-series iPads/Macs) to avoid E-core contention during token decode.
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

bool runtime_metal_available() noexcept {
#if defined(__APPLE__)
  if (is_ios_simulator()) return false;
  ensure_backend_initialized();
  return llama_supports_gpu_offload();
#else
  return false;
#endif
}

int32_t recommended_gpu_layers() noexcept {
  if (is_ios_device() && runtime_metal_available()) {
    // Offload all 28 layers of Tally-1 0.6B onto Apple Metal GPU.
    return 99;
  }
  return 0;
}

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
    // On Darwin ru_maxrss is in bytes.
    return static_cast<uint64_t>(usage.ru_maxrss);
  }
  return 0;
#elif defined(__linux__)
  std::ifstream status("/proc/self/status");
  std::string line;
  while (std::getline(status, line)) {
    if (line.rfind("VmHWM:", 0) == 0) {
      std::istringstream iss(line.substr(6));
      uint64_t kb = 0;
      if (iss >> kb) {
        return kb * 1024ULL;
      }
    }
  }
  struct rusage usage {};
  if (getrusage(RUSAGE_SELF, &usage) == 0 && usage.ru_maxrss > 0) {
    // On Linux ru_maxrss is in kilobytes.
    return static_cast<uint64_t>(usage.ru_maxrss) * 1024ULL;
  }
  return 0;
#else
  return 0;
#endif
}

std::string json_escape(const std::string& input) {
  std::string out;
  out.reserve(input.size() + 8);
  for (unsigned char c : input) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\b': out += "\\b"; break;
      case '\f': out += "\\f"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (c < 0x20) {
          char buf[8];
          std::snprintf(buf, sizeof(buf), "\\u%04x", c);
          out += buf;
        } else {
          out.push_back(static_cast<char>(c));
        }
        break;
    }
  }
  return out;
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
    set_error(TALLY_ERR_TOKENIZE, "Input prompt exceeds int32 length limit",
              err_out);
    return false;
  }

  const int32_t len32 = static_cast<int32_t>(text_len);
  const int32_t probe = llama_tokenize(
      vocab, text, len32, nullptr, 0, add_special, parse_special);
  if (probe == INT32_MIN) {
    set_error(TALLY_ERR_TOKENIZE, "Tokenization overflow", err_out);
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
    set_error(TALLY_ERR_TOKENIZE, "llama_tokenize failed", err_out);
    return false;
  }
  out_tokens.resize(static_cast<size_t>(actual));
  return true;
}

// Extracts complete valid UTF-8 prefix bytes from `pending` into `flushed`,
// leaving any trailing incomplete multi-byte sequence in `pending` for the
// next token piece. Invalid bytes are replaced with U+FFFD so Dart Utf8
// decoding never throws on split CJK/UTF-8 BPE tokens.
void flush_complete_utf8(std::string& pending, std::string& flushed) {
  flushed.clear();
  size_t i = 0;
  const size_t n = pending.size();
  while (i < n) {
    const uint8_t b0 = static_cast<uint8_t>(pending[i]);
    size_t seq_len = 0;
    if ((b0 & 0x80U) == 0x00U) {
      seq_len = 1;
    } else if ((b0 & 0xE0U) == 0xC0U && b0 >= 0xC2U) {
      seq_len = 2;
    } else if ((b0 & 0xF0U) == 0xE0U) {
      seq_len = 3;
    } else if ((b0 & 0xF8U) == 0xF0U && b0 <= 0xF4U) {
      seq_len = 4;
    } else {
      flushed.append("\xEF\xBF\xBD");
      ++i;
      continue;
    }

    if (i + seq_len > n) {
      break;
    }

    bool valid = true;
    for (size_t k = 1; k < seq_len; ++k) {
      if ((static_cast<uint8_t>(pending[i + k]) & 0xC0U) != 0x80U) {
        valid = false;
        break;
      }
    }
    if (!valid) {
      flushed.append("\xEF\xBF\xBD");
      ++i;
      continue;
    }

    flushed.append(pending, i, seq_len);
    i += seq_len;
  }

  if (i > 0) {
    pending.erase(0, i);
  }
}

int32_t prefill_tokens_chunked(llama_context* ctx,
                               llama_batch_ext* batch,
                               const std::vector<llama_token>& tokens,
                               llama_pos start_pos,
                               bool request_final_logits,
                               volatile int32_t* cancel_flag_ptr,
                               bool& out_cancelled,
                               char** err_out) {
  out_cancelled = false;
  if (tokens.empty()) return TALLY_OK;

  const int32_t batch_cap =
      std::max<int32_t>(1, static_cast<int32_t>(llama_n_batch(ctx)));
  const size_t total = tokens.size();
  size_t offset = 0;

  while (offset < total) {
    if (is_cancelled(cancel_flag_ptr)) {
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
        set_error(TALLY_ERR_DECODE, "llama_batch_ext_add_token failed",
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
    if (rc == 2 || is_cancelled(cancel_flag_ptr)) {
      out_cancelled = true;
      return TALLY_OK;
    }
    if (rc != 0) {
      set_error(TALLY_ERR_DECODE,
                "llama_process prefill failed with code " + std::to_string(rc),
                err_out);
      return TALLY_ERR_DECODE;
    }

    offset += static_cast<size_t>(chunk);
  }
  return TALLY_OK;
}

}  // namespace

struct tally_engine {
  llama_model* model = nullptr;
  llama_context* ctx = nullptr;
  const llama_vocab* vocab = nullptr;
  std::string backend_name = "cpu";
  std::string prefix_hash;
  std::vector<llama_token> cached_prefix_tokens;
  int32_t n_keep = 0;
  uint32_t n_ctx = kDefaultContextSize;
  int32_t n_gpu_layers = 0;

  ~tally_engine() {
    if (ctx != nullptr) {
      llama_free(ctx);
      ctx = nullptr;
    }
    if (model != nullptr) {
      llama_model_free(model);
      model = nullptr;
    }
  }
};

extern "C" {

int32_t tally_abi_version(void) { return TALLY_BRIDGE_ABI_VERSION; }

int32_t tally_last_error_code(void) { return g_last_error_code; }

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

uint64_t tally_available_memory_bytes(void) {
  try {
#if defined(__APPLE__) && defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE && \
    (!defined(TARGET_OS_SIMULATOR) || !TARGET_OS_SIMULATOR)
    return static_cast<uint64_t>(os_proc_available_memory());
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
    return available_pages * static_cast<uint64_t>(page_size);
#elif defined(__linux__)
    std::ifstream meminfo("/proc/meminfo");
    std::string line;
    uint64_t mem_free_kb = 0;
    while (std::getline(meminfo, line)) {
      if (line.rfind("MemAvailable:", 0) == 0) {
        std::istringstream iss(line.substr(13));
        uint64_t kb = 0;
        if (iss >> kb) {
          return kb * 1024ULL;
        }
      } else if (line.rfind("MemFree:", 0) == 0) {
        std::istringstream iss(line.substr(8));
        iss >> mem_free_kb;
      }
    }
    return mem_free_kb * 1024ULL;
#else
    return 0;
#endif
  } catch (...) {
    return 0;
  }
}

char* tally_runtime_info(void) {
  try {
    const bool metal = runtime_metal_available();
    const char* backend = metal ? "metal" : "cpu";
    const uint64_t avail = tally_available_memory_bytes();
    std::ostringstream oss;
    oss << "{"
        << "\"abi_version\":" << TALLY_BRIDGE_ABI_VERSION << ","
        << "\"backend_name\":\"" << json_escape(backend) << "\","
        << "\"arch_abi\":\"" << json_escape(current_arch_abi()) << "\","
        << "\"metal_supported\":" << (metal ? "true" : "false") << ","
        << "\"flash_attn_supported\":true,"
        << "\"kv_q8_supported\":true,"
        << "\"is_simulator\":" << (is_ios_simulator() ? "true" : "false") << ","
        << "\"available_memory_bytes\":" << avail << ","
        << "\"recommended_threads\":" << recommended_decode_threads() << ","
        << "\"recommended_threads_batch\":" << recommended_batch_threads()
        << ","
        << "\"recommended_gpu_layers\":" << recommended_gpu_layers() << ","
        << "\"llama_cpp_tag\":\"" << json_escape(TALLY_LLAMA_CPP_TAG) << "\""
        << "}";
    return dup_cstr(oss.str());
  } catch (...) {
    return nullptr;
  }
}

tally_engine* tally_engine_create(const tally_config* cfg, char** err_out) {
  clear_error(err_out);
  try {
    if (cfg == nullptr || cfg->model_path == nullptr ||
        cfg->model_path[0] == '\0') {
      set_error(TALLY_ERR_INVALID_ARG,
                "tally_engine_create requires a non-empty model_path", err_out);
      return nullptr;
    }

    const uint64_t min_mem = cfg->min_available_memory_bytes;
    if (min_mem > 0) {
      const uint64_t avail = tally_available_memory_bytes();
      if (avail > 0 && avail < min_mem) {
        std::ostringstream oss;
        oss << "Insufficient available memory: available=" << avail
            << " bytes, required=" << min_mem << " bytes";
        set_error(TALLY_ERR_INSUFFICIENT_MEMORY, oss.str(), err_out);
        return nullptr;
      }
    }

    ensure_backend_initialized();

    const bool metal_ok = runtime_metal_available();
    int32_t ngl = cfg->n_gpu_layers;
    if (ngl < 0) {
      ngl = recommended_gpu_layers();
    }
    if (is_ios_simulator() || !metal_ok) {
      ngl = 0;
    }

    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = ngl;
    // Never mlock on mobile to avoid OS memory pressure / Jetsam kills.
    mparams.load_mode =
        cfg->use_mmap ? LLAMA_LOAD_MODE_MMAP : LLAMA_LOAD_MODE_NONE;

    llama_model* model = llama_model_load_from_file(cfg->model_path, mparams);
    if (model == nullptr) {
      set_error(TALLY_ERR_MODEL_LOAD,
                std::string("Failed to load GGUF model: ") + cfg->model_path,
                err_out);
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

    llama_context* ctx = llama_init_from_model(model, cparams);
    if (ctx == nullptr) {
      llama_model_free(model);
      set_error(TALLY_ERR_CONTEXT_INIT, "Failed to initialize llama_context",
                err_out);
      return nullptr;
    }

    auto* engine = new (std::nothrow) tally_engine();
    if (engine == nullptr) {
      llama_free(ctx);
      llama_model_free(model);
      set_error(TALLY_ERR_INTERNAL, "Out of memory allocating tally_engine",
                err_out);
      return nullptr;
    }

    engine->model = model;
    engine->ctx = ctx;
    engine->vocab = llama_model_get_vocab(model);
    engine->n_ctx = llama_n_ctx(ctx);
    engine->n_gpu_layers = ngl;
    engine->backend_name = (ngl > 0 && metal_ok) ? "metal" : "cpu";
    return engine;
  } catch (const std::exception& ex) {
    set_error(TALLY_ERR_INTERNAL, ex.what(), err_out);
    return nullptr;
  } catch (...) {
    set_error(TALLY_ERR_INTERNAL, "Unknown C++ error in tally_engine_create",
              err_out);
    return nullptr;
  }
}

int32_t tally_engine_set_prefix(tally_engine* handle,
                                const char* system_prefix_utf8,
                                const char* prefix_hash_utf8,
                                tally_prefix_stats* stats_out,
                                char** err_out) {
  clear_error(err_out);
  if (stats_out != nullptr) {
    *stats_out = tally_prefix_stats{};
  }
  try {
    if (handle == nullptr || handle->ctx == nullptr ||
        handle->vocab == nullptr || system_prefix_utf8 == nullptr) {
      set_error(TALLY_ERR_INVALID_ARG,
                "tally_engine_set_prefix requires valid handle and prefix",
                err_out);
      return TALLY_ERR_INVALID_ARG;
    }

    const std::string incoming_hash =
        prefix_hash_utf8 != nullptr ? std::string(prefix_hash_utf8)
                                    : std::string();
    if (!incoming_hash.empty() && handle->n_keep > 0 &&
        handle->prefix_hash == incoming_hash) {
      if (stats_out != nullptr) {
        stats_out->prompt_tokens = handle->n_keep;
        stats_out->cache_hit = 1;
        stats_out->prefill_ms = 0.0;
      }
      return TALLY_OK;
    }

    const auto t0 = std::chrono::steady_clock::now();

    llama_memory_clear(llama_get_memory(handle->ctx), true);
    handle->n_keep = 0;
    handle->prefix_hash.clear();
    handle->cached_prefix_tokens.clear();

    std::vector<llama_token> prefix_tokens;
    const size_t prefix_len = std::strlen(system_prefix_utf8);
    if (!tokenize_utf8(handle->vocab, system_prefix_utf8, prefix_len,
                       /*add_special=*/true, /*parse_special=*/true,
                       prefix_tokens, err_out)) {
      return g_last_error_code;
    }

    if (prefix_tokens.size() >= handle->n_ctx) {
      set_error(TALLY_ERR_CONTEXT_OVERFLOW,
                "System prefix exceeds context window", err_out);
      return TALLY_ERR_CONTEXT_OVERFLOW;
    }

    if (!prefix_tokens.empty()) {
      llama_batch_ext* batch = llama_batch_ext_init(handle->ctx);
      if (batch == nullptr) {
        set_error(TALLY_ERR_INTERNAL, "llama_batch_ext_init failed", err_out);
        return TALLY_ERR_INTERNAL;
      }
      bool cancelled = false;
      const int32_t rc = prefill_tokens_chunked(
          handle->ctx, batch, prefix_tokens, /*start_pos=*/0,
          /*request_final_logits=*/true, nullptr, cancelled, err_out);
      llama_batch_ext_free(batch);
      if (rc != TALLY_OK) {
        llama_memory_clear(llama_get_memory(handle->ctx), true);
        return rc;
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
      stats_out->prefill_ms = elapsed_ms;
    }
    return TALLY_OK;
  } catch (const std::exception& ex) {
    set_error(TALLY_ERR_INTERNAL, ex.what(), err_out);
    return TALLY_ERR_INTERNAL;
  } catch (...) {
    set_error(TALLY_ERR_INTERNAL,
              "Unknown C++ error in tally_engine_set_prefix", err_out);
    return TALLY_ERR_INTERNAL;
  }
}

int32_t tally_engine_generate(tally_engine* handle,
                              const char* user_suffix_utf8,
                              const char* gbnf_grammar_utf8,
                              int32_t max_tokens,
                              volatile int32_t* cancel_flag_ptr,
                              tally_token_callback token_cb,
                              void* user_data,
                              tally_generate_result* result_out,
                              char** err_out) {
  clear_error(err_out);
  if (result_out != nullptr) {
    *result_out = tally_generate_result{};
  }
  try {
    if (handle == nullptr || handle->ctx == nullptr ||
        handle->vocab == nullptr || user_suffix_utf8 == nullptr ||
        result_out == nullptr) {
      set_error(TALLY_ERR_INVALID_ARG,
                "tally_engine_generate requires valid handle, prompt, and "
                "result_out",
                err_out);
      return TALLY_ERR_INVALID_ARG;
    }

    const int32_t token_budget = max_tokens > 0 ? max_tokens : 512;
    const auto t_start = std::chrono::steady_clock::now();

    AbortCallbackGuard abort_guard(handle->ctx, cancel_flag_ptr);

    llama_memory_t mem = llama_get_memory(handle->ctx);
    llama_batch_ext* batch = llama_batch_ext_init(handle->ctx);
    if (batch == nullptr) {
      set_error(TALLY_ERR_INTERNAL, "llama_batch_ext_init failed", err_out);
      return TALLY_ERR_INTERNAL;
    }

    struct BatchGuard {
      llama_batch_ext* b;
      ~BatchGuard() {
        if (b != nullptr) llama_batch_ext_free(b);
      }
    } batch_guard{batch};

    int32_t cached_prefix_tokens = handle->n_keep;
    if (handle->n_keep > 0) {
      // Retain pinned system-prompt KV prefix [0, n_keep) and evict prior
      // user + assistant tokens.
      if (!llama_memory_seq_rm(mem, 0, handle->n_keep, -1)) {
        // Fallback for non-slicable memory layouts: clear and replay prefix.
        llama_memory_clear(mem, true);
        cached_prefix_tokens = 0;
        if (!handle->cached_prefix_tokens.empty()) {
          bool cancelled = false;
          const int32_t rc = prefill_tokens_chunked(
              handle->ctx, batch, handle->cached_prefix_tokens, 0,
              /*request_final_logits=*/false, cancel_flag_ptr, cancelled,
              err_out);
          if (rc != TALLY_OK) return rc;
          if (cancelled) {
            result_out->text = dup_cstr("");
            result_out->backend_name = dup_cstr(handle->backend_name);
            result_out->cancelled = 1;
            result_out->peak_rss_bytes = query_peak_rss_bytes();
            return TALLY_OK;
          }
        }
      }
    } else {
      llama_memory_clear(mem, true);
    }

    std::vector<llama_token> suffix_tokens;
    const size_t suffix_len = std::strlen(user_suffix_utf8);
    if (!tokenize_utf8(handle->vocab, user_suffix_utf8, suffix_len,
                       /*add_special=*/(handle->n_keep == 0),
                       /*parse_special=*/true, suffix_tokens, err_out)) {
      return g_last_error_code;
    }

    const int32_t total_prompt_tokens =
        handle->n_keep + static_cast<int32_t>(suffix_tokens.size());
    if (total_prompt_tokens <= 0) {
      set_error(TALLY_ERR_INVALID_ARG, "Empty prompt cannot be evaluated",
                err_out);
      return TALLY_ERR_INVALID_ARG;
    }
    if (static_cast<uint32_t>(total_prompt_tokens) >= handle->n_ctx) {
      set_error(TALLY_ERR_CONTEXT_OVERFLOW,
                "Prompt exceeds context window (" +
                    std::to_string(total_prompt_tokens) + " >= " +
                    std::to_string(handle->n_ctx) + ")",
                err_out);
      return TALLY_ERR_CONTEXT_OVERFLOW;
    }

    // Prefill user suffix starting right after n_keep.
    bool cancelled = false;
    if (!suffix_tokens.empty()) {
      const int32_t rc = prefill_tokens_chunked(
          handle->ctx, batch, suffix_tokens, handle->n_keep,
          /*request_final_logits=*/true, cancel_flag_ptr, cancelled, err_out);
      if (rc != TALLY_OK) return rc;
      if (cancelled) {
        result_out->text = dup_cstr("");
        result_out->backend_name = dup_cstr(handle->backend_name);
        result_out->prompt_tokens = total_prompt_tokens;
        result_out->cached_prefix_tokens = cached_prefix_tokens;
        result_out->cancelled = 1;
        result_out->peak_rss_bytes = query_peak_rss_bytes();
        return TALLY_OK;
      }
    }

    const auto t_prefill_end = std::chrono::steady_clock::now();
    const double prefill_ms =
        std::chrono::duration<double, std::milli>(t_prefill_end - t_start)
            .count();

    // Deterministic sampler chain: optional GBNF grammar -> greedy (temp=0).
    llama_sampler_chain_params sparams = llama_sampler_chain_default_params();
    sparams.no_perf = true;
    llama_sampler* sampler = llama_sampler_chain_init(sparams);
    if (sampler == nullptr) {
      set_error(TALLY_ERR_INTERNAL, "llama_sampler_chain_init failed", err_out);
      return TALLY_ERR_INTERNAL;
    }
    struct SamplerGuard {
      llama_sampler* s;
      ~SamplerGuard() {
        if (s != nullptr) llama_sampler_free(s);
      }
    } sampler_guard{sampler};

    if (gbnf_grammar_utf8 != nullptr && gbnf_grammar_utf8[0] != '\0') {
      llama_sampler* grammar =
          llama_sampler_init_grammar(handle->vocab, gbnf_grammar_utf8, "root");
      if (grammar == nullptr) {
        set_error(TALLY_ERR_GRAMMAR, "Failed to compile GBNF grammar", err_out);
        return TALLY_ERR_GRAMMAR;
      }
      llama_sampler_chain_add(sampler, grammar);
    }
    llama_sampler_chain_add(sampler, llama_sampler_init_greedy());

    std::string generated_utf8;
    std::string pending_utf8;
    std::string flushed_utf8;
    std::vector<char> piece_buf(256);

    int32_t cur_pos = total_prompt_tokens;
    int32_t generated_tokens = 0;
    double ttft_ms = prefill_ms;
    bool got_first_token = false;

    const int32_t max_new_tokens = std::min<int32_t>(
        token_budget, static_cast<int32_t>(handle->n_ctx) - cur_pos);

    for (int32_t step = 0; step < max_new_tokens; ++step) {
      if (is_cancelled(cancel_flag_ptr)) {
        cancelled = true;
        break;
      }

      const llama_token tok = llama_sampler_sample(sampler, handle->ctx, -1);
      if (!got_first_token) {
        got_first_token = true;
        const auto t_first = std::chrono::steady_clock::now();
        ttft_ms =
            std::chrono::duration<double, std::milli>(t_first - t_start)
                .count();
      }

      if (llama_vocab_is_eog(handle->vocab, tok)) {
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
        flush_complete_utf8(pending_utf8, flushed_utf8);
        if (!flushed_utf8.empty()) {
          generated_utf8.append(flushed_utf8);
          if (token_cb != nullptr) {
            token_cb(flushed_utf8.c_str(), user_data);
          }
        }
      }

      ++generated_tokens;

      if (is_cancelled(cancel_flag_ptr)) {
        cancelled = true;
        break;
      }

      if (step + 1 >= max_new_tokens) {
        break;
      }

      llama_batch_ext_clear(batch);
      const int32_t idx = llama_batch_ext_add_token(batch, 0, tok);
      if (idx < 0) {
        set_error(TALLY_ERR_DECODE, "llama_batch_ext_add_token failed",
                  err_out);
        return TALLY_ERR_DECODE;
      }
      const llama_pos pos = cur_pos++;
      llama_batch_ext_set_pos(batch, idx, &pos);
      llama_batch_ext_set_output_logits(batch, idx, true);

      const int32_t rc =
          llama_process(handle->ctx, LLAMA_PROCESS_TYPE_DECODE, batch);
      if (rc == 2 || is_cancelled(cancel_flag_ptr)) {
        cancelled = true;
        break;
      }
      if (rc != 0) {
        set_error(TALLY_ERR_DECODE,
                  "llama_process decode failed with code " + std::to_string(rc),
                  err_out);
        return TALLY_ERR_DECODE;
      }
    }

    if (!pending_utf8.empty()) {
      // Flush any trailing incomplete UTF-8 sequence safely as U+FFFD.
      generated_utf8.append("\xEF\xBF\xBD");
      if (token_cb != nullptr && !cancelled) {
        token_cb("\xEF\xBF\xBD", user_data);
      }
    }

    const auto t_end = std::chrono::steady_clock::now();
    const double decode_ms =
        std::chrono::duration<double, std::milli>(t_end - t_prefill_end)
            .count();

    result_out->text = dup_cstr(generated_utf8);
    result_out->backend_name = dup_cstr(handle->backend_name);
    result_out->ttft_ms = ttft_ms;
    result_out->prefill_ms = prefill_ms;
    result_out->decode_ms = decode_ms;
    result_out->prompt_tokens = total_prompt_tokens;
    result_out->cached_prefix_tokens = cached_prefix_tokens;
    result_out->generated_tokens = generated_tokens;
    result_out->cancelled = cancelled ? 1 : 0;
    result_out->peak_rss_bytes = query_peak_rss_bytes();
    return TALLY_OK;
  } catch (const std::exception& ex) {
    set_error(TALLY_ERR_INTERNAL, ex.what(), err_out);
    return TALLY_ERR_INTERNAL;
  } catch (...) {
    set_error(TALLY_ERR_INTERNAL, "Unknown C++ error in tally_engine_generate",
              err_out);
    return TALLY_ERR_INTERNAL;
  }
}

void tally_engine_clear_kv(tally_engine* handle) {
  if (handle == nullptr) return;
  try {
    if (handle->ctx != nullptr) {
      llama_memory_clear(llama_get_memory(handle->ctx), true);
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
    delete handle;
  } catch (...) {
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
