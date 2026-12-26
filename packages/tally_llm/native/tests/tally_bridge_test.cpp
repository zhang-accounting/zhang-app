#include "tally_bridge.h"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>

int main() {
  // 1. ABI version check.
  assert(tally_abi_version() == TALLY_BRIDGE_ABI_VERSION);

  // 2. Default configuration contract.
  const tally_config defaults = tally_config_default();
  assert(defaults.model_path == nullptr);
  assert(defaults.n_ctx == 2048);
  assert(defaults.n_batch == 512);
  assert(defaults.n_ubatch == 256);
  assert(defaults.n_threads >= 1);
  assert(defaults.n_threads_batch >= 1);
  assert(defaults.kv_cache_q8 == 1);
  assert(defaults.flash_attn == 1);
  assert(defaults.use_mmap == 1);
  assert(defaults.min_available_memory_bytes == 450ULL * 1024ULL * 1024ULL);

  // 3. Available memory query on host Linux/macOS.
  const uint64_t avail_mem = tally_available_memory_bytes();
  assert(avail_mem > 0);

  // 4. Runtime info JSON payload & clean deallocation.
  char* info_raw = tally_runtime_info();
  assert(info_raw != nullptr);
  const std::string info(info_raw);
  tally_free_string(info_raw);
  assert(info.find("\"abi_version\":1") != std::string::npos);
  assert(info.find("\"backend_name\":") != std::string::npos);
  assert(info.find("\"arch_abi\":") != std::string::npos);
  assert(info.find("\"flash_attn_supported\":true") != std::string::npos);
  assert(info.find("\"kv_q8_supported\":true") != std::string::npos);
  assert(info.find("\"available_memory_bytes\":") != std::string::npos);
  assert(info.find("\"llama_cpp_tag\":\"b13718\"") != std::string::npos);

  // 5. Null / empty argument validation.
  char* err = nullptr;
  assert(tally_engine_create(nullptr, &err) == nullptr);
  assert(tally_last_error_code() == TALLY_ERR_INVALID_ARG);
  assert(err != nullptr && std::strlen(err) > 0);
  tally_free_string(err);
  err = nullptr;

  tally_config empty_path_cfg = defaults;
  empty_path_cfg.model_path = "";
  assert(tally_engine_create(&empty_path_cfg, &err) == nullptr);
  assert(tally_last_error_code() == TALLY_ERR_INVALID_ARG);
  assert(err != nullptr);
  tally_free_string(err);
  err = nullptr;

  // 6. Memory guard refuses load gracefully before opening model.
  tally_config high_mem_cfg = defaults;
  high_mem_cfg.model_path = "/nonexistent/tally.gguf";
  high_mem_cfg.min_available_memory_bytes = UINT64_MAX;
  assert(tally_engine_create(&high_mem_cfg, &err) == nullptr);
  assert(tally_last_error_code() == TALLY_ERR_INSUFFICIENT_MEMORY);
  assert(err != nullptr);
  assert(std::string(err).find("Insufficient available memory") !=
         std::string::npos);
  tally_free_string(err);
  err = nullptr;

  // 7. Missing model path returns TALLY_ERR_MODEL_LOAD without crashing.
  tally_config missing_cfg = defaults;
  missing_cfg.model_path = "/nonexistent/path/to/tally-1.gguf";
  missing_cfg.min_available_memory_bytes = 0;
  assert(tally_engine_create(&missing_cfg, &err) == nullptr);
  assert(tally_last_error_code() == TALLY_ERR_MODEL_LOAD);
  assert(err != nullptr);
  tally_free_string(err);
  err = nullptr;

  // 8. Null handle safety on prefix, generate, clear, destroy, free helpers.
  tally_prefix_stats pstats{};
  assert(tally_engine_set_prefix(nullptr, "sys", "hash", &pstats, &err) ==
         TALLY_ERR_INVALID_ARG);
  tally_free_string(err);
  err = nullptr;

  tally_generate_result gres{};
  assert(tally_engine_generate(nullptr, "usr", nullptr, 64, nullptr, nullptr,
                               nullptr, &gres, &err) == TALLY_ERR_INVALID_ARG);
  tally_free_string(err);
  err = nullptr;

  tally_engine_clear_kv(nullptr);
  tally_engine_destroy(nullptr);
  tally_free_string(nullptr);
  tally_result_free(nullptr);
  tally_result_free(&gres);

  std::printf("tally_bridge_test: ALL PASSED (avail_mem=%llu MiB)\n",
              static_cast<unsigned long long>(avail_mem / (1024ULL * 1024ULL)));
  return 0;
}
