#include "tally_bridge.h"
#include "tally_utf8.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {

int g_checks_executed = 0;

// Always-executed check macro (NEVER compiled out by -DNDEBUG in Release).
#define TALLY_CHECK(cond)                                                     \
  do {                                                                        \
    ++g_checks_executed;                                                      \
    if (!(cond)) {                                                            \
      std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);    \
      std::exit(1);                                                           \
    }                                                                         \
  } while (0)

#define TALLY_CHECK_OK(rc_val, err_ptr)                                       \
  do {                                                                        \
    ++g_checks_executed;                                                      \
    if ((rc_val) != TALLY_OK) {                                               \
      std::fprintf(stderr, "FAIL %s:%d: rc=%d err=%s\n", __FILE__, __LINE__,  \
                   static_cast<int>(rc_val),                                  \
                   (err_ptr) ? (err_ptr) : "(null)");                         \
      std::exit(1);                                                           \
    }                                                                         \
  } while (0)

void set_test_avail_mem(const char* val) {
#if defined(_WIN32)
  _putenv_s("TALLY_TEST_AVAILABLE_MEMORY_BYTES", val ? val : "");
#else
  if (val == nullptr) {
    unsetenv("TALLY_TEST_AVAILABLE_MEMORY_BYTES");
  } else {
    setenv("TALLY_TEST_AVAILABLE_MEMORY_BYTES", val, 1);
  }
#endif
}

struct StreamCollector {
  std::string combined;
  std::vector<std::string> chunks;
  int32_t* cancel_after_flag = nullptr;
  bool global_cancel = false;
  int cancel_after_chunks = 0;
};

void collect_token_cb(const char* bytes, size_t len, void* user_data) {
  auto* col = static_cast<StreamCollector*>(user_data);
  col->combined.append(bytes, len);
  col->chunks.emplace_back(bytes, len);
  if (col->cancel_after_chunks > 0 &&
      static_cast<int>(col->chunks.size()) >= col->cancel_after_chunks) {
    if (col->cancel_after_flag != nullptr) {
      tally_cancel_flag_set(col->cancel_after_flag, 1);
    }
    if (col->global_cancel) {
      tally_signal_global_cancel();
    }
  }
}

void test_utf8_streaming_sanitizer() {
  std::string pending;
  std::string flushed;
  std::string out;

  // 1. Byte-by-byte Chinese ("星巴克"), Japanese ("珈琲"), 4-byte emoji ("☕" + "🧾").
  const std::string valid_sample =
      "\xE6\x98\x9F\xE5\xB7\xB4\xE5\x85\x8B"
      "\xE7\x8F\x88\xE7\x90\xB2"
      "\xF0\x9F\xA7\xBE";
  for (char c : valid_sample) {
    pending.push_back(c);
    tally_utf8::flush_streaming_utf8(pending, flushed, false);
    out.append(flushed);
  }
  TALLY_CHECK(pending.empty());
  TALLY_CHECK(out == valid_sample);

  // 2. Overlong 3-byte (E0 80 AF) & 4-byte (F0 80 80 AF) must be replaced.
  pending = std::string("\xE0\x80\xAF", 3);
  tally_utf8::flush_streaming_utf8(pending, flushed, true);
  TALLY_CHECK(flushed.find("\xEF\xBF\xBD") != std::string::npos);
  TALLY_CHECK(flushed.find("/") == std::string::npos);

  pending = std::string("\xF0\x80\x80\xAF", 4);
  tally_utf8::flush_streaming_utf8(pending, flushed, true);
  TALLY_CHECK(flushed.find("\xEF\xBF\xBD") != std::string::npos);
  TALLY_CHECK(flushed.find("/") == std::string::npos);

  // 3. UTF-16 surrogate U+D800 (ED A0 80) must be replaced immediately.
  pending = std::string("\xED\xA0\x80", 3);
  tally_utf8::flush_streaming_utf8(pending, flushed, false);
  TALLY_CHECK(flushed == "\xEF\xBF\xBD\xEF\xBF\xBD\xEF\xBF\xBD");
  TALLY_CHECK(pending.empty());

  // 4. Above U+10FFFF (F4 90 80 80) must be replaced.
  pending = std::string("\xF4\x90\x80\x80", 4);
  tally_utf8::flush_streaming_utf8(pending, flushed, true);
  TALLY_CHECK(flushed == "\xEF\xBF\xBD\xEF\xBF\xBD\xEF\xBF\xBD\xEF\xBF\xBD");

  // 5. Embedded NUL replaced with U+FFFD, preserving trailing valid text.
  pending = std::string("a\0b", 3);
  tally_utf8::flush_streaming_utf8(pending, flushed, true);
  TALLY_CHECK(flushed == "a\xEF\xBF\xBD" "b");

  // 6. Truncated valid 3-byte prefix at end-of-stream emits one U+FFFD.
  pending = std::string("\xE6\x98", 2);
  tally_utf8::flush_streaming_utf8(pending, flushed, false);
  TALLY_CHECK(flushed.empty());
  TALLY_CHECK(pending.size() == 2);
  tally_utf8::flush_streaming_utf8(pending, flushed, true);
  TALLY_CHECK(flushed == "\xEF\xBF\xBD");
  TALLY_CHECK(pending.empty());

  // 7. UTF-8-safe diagnostic prefix truncation: 179 ASCII bytes + Chinese
  //    '账' (\xE8\xB4\xA6, 3 bytes) + Japanese '円' (\xE5\x86\x86) must never
  //    be sliced mid-character at byte 180.
  const std::string cjk_boundary =
      std::string(179, 'a') + "\xE8\xB4\xA6\xE5\x86\x86.gguf";
  char safe_buf[181];
  const size_t safe_len = tally_utf8::sanitize_utf8_prefix(
      cjk_boundary.c_str(), 180, safe_buf, sizeof(safe_buf));
  TALLY_CHECK(safe_len == 179);
  TALLY_CHECK(std::string(safe_buf) == std::string(179, 'a'));

  // End-to-end model_path error check with CJK boundary path.
  tally_config bad_path_cfg = tally_config_default();
  bad_path_cfg.model_path = cjk_boundary.c_str();
  bad_path_cfg.min_available_memory_bytes = 0;
  char* err = nullptr;
  TALLY_CHECK(tally_engine_create(&bad_path_cfg, &err) == nullptr);
  TALLY_CHECK(tally_last_error_code() == TALLY_ERR_MODEL_LOAD);
  TALLY_CHECK(err != nullptr);
  std::string err_check(err);
  std::string validated;
  tally_utf8::flush_streaming_utf8(err_check, validated, true);
  TALLY_CHECK(err_check.empty());
  TALLY_CHECK(validated.find("\xEF\xBF\xBD") == std::string::npos);
  TALLY_CHECK(validated == std::string("Failed to load GGUF model: ") +
                               std::string(179, 'a'));
  tally_free_string(err);
}

void test_memory_guard_boundaries() {
  const uint64_t k450MiB = 450ULL * 1024ULL * 1024ULL;
  const uint64_t k449MiB = 449ULL * 1024ULL * 1024ULL;
  char* err = nullptr;

  // Case 1: OS reports 0 available memory (e.g. iOS Jetsam over-limit) -> REJECT.
  set_test_avail_mem("0");
  uint64_t queried = 123;
  TALLY_CHECK(tally_query_available_memory(&queried) == 1);
  TALLY_CHECK(queried == 0);
  tally_config cfg = tally_config_default();
  cfg.model_path = "/nonexistent/tally.gguf";
  cfg.min_available_memory_bytes = k450MiB;
  TALLY_CHECK(tally_engine_create(&cfg, &err) == nullptr);
  TALLY_CHECK(tally_last_error_code() == TALLY_ERR_INSUFFICIENT_MEMORY);
  TALLY_CHECK(err != nullptr);
  tally_free_string(err);
  err = nullptr;

  // Case 2: 449 MiB (< 450 MiB) -> REJECT with INSUFFICIENT_MEMORY.
  set_test_avail_mem(std::to_string(k449MiB).c_str());
  TALLY_CHECK(tally_engine_create(&cfg, &err) == nullptr);
  TALLY_CHECK(tally_last_error_code() == TALLY_ERR_INSUFFICIENT_MEMORY);
  tally_free_string(err);
  err = nullptr;

  // Case 3: Exactly 450 MiB (>= 450 MiB) -> passes memory guard, hits MODEL_LOAD.
  set_test_avail_mem(std::to_string(k450MiB).c_str());
  TALLY_CHECK(tally_engine_create(&cfg, &err) == nullptr);
  TALLY_CHECK(tally_last_error_code() == TALLY_ERR_MODEL_LOAD);
  tally_free_string(err);
  err = nullptr;

  // Case 4: Unknown memory with active threshold -> fail closed INSUFFICIENT_MEMORY.
  set_test_avail_mem("unknown");
  TALLY_CHECK(tally_query_available_memory(&queried) == 0);
  TALLY_CHECK(tally_engine_create(&cfg, &err) == nullptr);
  TALLY_CHECK(tally_last_error_code() == TALLY_ERR_INSUFFICIENT_MEMORY);
  tally_free_string(err);
  err = nullptr;

  // Case 5: Threshold disabled (0) with 0 available memory -> bypasses guard.
  set_test_avail_mem("0");
  cfg.min_available_memory_bytes = 0;
  TALLY_CHECK(tally_engine_create(&cfg, &err) == nullptr);
  TALLY_CHECK(tally_last_error_code() == TALLY_ERR_MODEL_LOAD);
  tally_free_string(err);
  err = nullptr;

  set_test_avail_mem(nullptr);
}

void test_real_tiny_gguf(const char* model_path) {
  char* err = nullptr;
  tally_config cfg = tally_config_default();
  cfg.model_path = model_path;
  // Flash Attention aligns n_ctx to a multiple of 256 in llama.cpp.
  cfg.n_ctx = 256;
  cfg.n_batch = 64;
  cfg.n_ubatch = 32;
  cfg.n_gpu_layers = 0;
  cfg.min_available_memory_bytes = 0;

  tally_engine* engine = tally_engine_create(&cfg, &err);
  TALLY_CHECK(engine != nullptr);
  TALLY_CHECK(err == nullptr);

  // 1. Set prefix (miss -> prefill, then hit -> 0 ms).
  const std::string prefix_a = "SYS:A ";
  const std::string hash_a = "hash-a";
  tally_prefix_stats pstats{};
  int32_t rc = tally_engine_set_prefix(
      engine, prefix_a.data(), prefix_a.size(), hash_a.data(), hash_a.size(),
      nullptr, &pstats, &err);
  TALLY_CHECK_OK(rc, err);
  TALLY_CHECK(pstats.cache_hit == 0);
  TALLY_CHECK(pstats.prompt_tokens > 0);
  TALLY_CHECK(pstats.cancelled == 0);

  tally_prefix_stats pstats_hit{};
  rc = tally_engine_set_prefix(
      engine, prefix_a.data(), prefix_a.size(), hash_a.data(), hash_a.size(),
      nullptr, &pstats_hit, &err);
  TALLY_CHECK(rc == TALLY_OK);
  TALLY_CHECK(pstats_hit.cache_hit == 1);
  TALLY_CHECK(pstats_hit.prefill_ms == 0.0);
  TALLY_CHECK(pstats_hit.prompt_tokens == pstats.prompt_tokens);

  // 2. Embedded NUL rejected cleanly.
  const std::string bad_nul("abc\0def", 7);
  rc = tally_engine_set_prefix(
      engine, bad_nul.data(), bad_nul.size(), "h", 1, nullptr, &pstats, &err);
  TALLY_CHECK(rc == TALLY_ERR_INVALID_ARG);
  tally_free_string(err);
  err = nullptr;

  // 3. Pre-cancelled set_prefix returns TALLY_ERR_CANCELLED immediately.
  int32_t pre_cancel = 0;
  tally_cancel_flag_set(&pre_cancel, 1);
  const std::string prefix_c = "SYS:C ";
  rc = tally_engine_set_prefix(
      engine, prefix_c.data(), prefix_c.size(), "hash-c", 6, &pre_cancel,
      &pstats, &err);
  TALLY_CHECK(rc == TALLY_ERR_CANCELLED);
  TALLY_CHECK(pstats.cancelled == 1);
  tally_free_string(err);
  err = nullptr;

  // 4. Re-pin prefix A -> overflow prefix B -> re-pin prefix A.
  const std::string huge_prefix(300, 'X');
  rc = tally_engine_set_prefix(
      engine, huge_prefix.data(), huge_prefix.size(), "hash-huge", 9, nullptr,
      &pstats, &err);
  TALLY_CHECK(rc == TALLY_ERR_CONTEXT_OVERFLOW);
  tally_free_string(err);
  err = nullptr;

  rc = tally_engine_set_prefix(
      engine, prefix_a.data(), prefix_a.size(), hash_a.data(), hash_a.size(),
      nullptr, &pstats, &err);
  TALLY_CHECK(rc == TALLY_OK);
  TALLY_CHECK(pstats.cache_hit == 0);

  // 5. Empty user_suffix rejected.
  tally_generate_result gres{};
  rc = tally_engine_generate(engine, "", 0, nullptr, 0, 8, nullptr, nullptr,
                             nullptr, &gres, &err);
  TALLY_CHECK(rc == TALLY_ERR_INVALID_ARG);
  tally_free_string(err);
  err = nullptr;

  // 6. Invalid GBNF grammar rejected with TALLY_ERR_GRAMMAR.
  const std::string suffix = "U:1";
  const std::string bad_grammar = "root ::= (((";
  rc = tally_engine_generate(
      engine, suffix.data(), suffix.size(), bad_grammar.data(),
      bad_grammar.size(), 8, nullptr, nullptr, nullptr, &gres, &err);
  TALLY_CHECK(rc == TALLY_ERR_GRAMMAR);
  tally_free_string(err);
  err = nullptr;

  // 7. Valid GBNF grammar forces exact deterministic JSON output + streaming.
  const std::string strict_grammar = "root ::= \"{\\\"a\\\":1}\"";
  StreamCollector collector;
  int32_t cancel_flag = 0;
  rc = tally_engine_generate(
      engine, suffix.data(), suffix.size(), strict_grammar.data(),
      strict_grammar.size(), 32, &cancel_flag, collect_token_cb, &collector,
      &gres, &err);
  TALLY_CHECK_OK(rc, err);
  TALLY_CHECK(gres.cancelled == 0);
  TALLY_CHECK(gres.stop_reason == TALLY_STOP_EOG);
  TALLY_CHECK(gres.cached_prefix_tokens == pstats.prompt_tokens);
  TALLY_CHECK(gres.text != nullptr);
  TALLY_CHECK(std::string(gres.text, gres.text_len) == "{\"a\":1}");
  TALLY_CHECK(collector.combined == "{\"a\":1}");
  TALLY_CHECK(!collector.chunks.empty());
  tally_result_free(&gres);

  // 8. Mid-stream atomic cancellation via tally_cancel_flag_set().
  StreamCollector cancel_col;
  int32_t mid_cancel = 0;
  cancel_col.cancel_after_flag = &mid_cancel;
  cancel_col.cancel_after_chunks = 1;
  rc = tally_engine_generate(
      engine, suffix.data(), suffix.size(), strict_grammar.data(),
      strict_grammar.size(), 32, &mid_cancel, collect_token_cb, &cancel_col,
      &gres, &err);
  TALLY_CHECK(rc == TALLY_OK);
  TALLY_CHECK(gres.cancelled == 1);
  TALLY_CHECK(gres.stop_reason == TALLY_STOP_CANCELLED);
  TALLY_CHECK(gres.generated_tokens >= 1);
  TALLY_CHECK(gres.generated_tokens < 7);
  tally_result_free(&gres);

  // 9. Context-full truncation reports TALLY_STOP_CONTEXT_FULL (not EOG).
  tally_engine_clear_kv(engine);
  const std::string almost_full(254, 'a');  // BOS + 254 tokens = 255 of 256 ctx
  rc = tally_engine_generate(
      engine, almost_full.data(), almost_full.size(), strict_grammar.data(),
      strict_grammar.size(), 32, nullptr, nullptr, nullptr, &gres, &err);
  TALLY_CHECK_OK(rc, err);
  TALLY_CHECK(gres.stop_reason == TALLY_STOP_CONTEXT_FULL);
  TALLY_CHECK(gres.generated_tokens == 1);
  tally_result_free(&gres);

  // 10. Exact context overflow (prompt >= n_ctx) returns TALLY_ERR_CONTEXT_OVERFLOW.
  const std::string exact_full(256, 'a');
  rc = tally_engine_generate(
      engine, exact_full.data(), exact_full.size(), nullptr, 0, 8, nullptr,
      nullptr, nullptr, &gres, &err);
  TALLY_CHECK(rc == TALLY_ERR_CONTEXT_OVERFLOW);
  tally_free_string(err);
  err = nullptr;

  // 11. Clear KV and reuse cleanly, plus global atomic cancel broadcast.
  TALLY_CHECK(tally_active_engine_count() == 1);
  tally_engine_clear_kv(engine);
  StreamCollector global_cancel_col;
  global_cancel_col.global_cancel = true;
  global_cancel_col.cancel_after_chunks = 1;
  rc = tally_engine_generate(
      engine, suffix.data(), suffix.size(), strict_grammar.data(),
      strict_grammar.size(), 32, nullptr, collect_token_cb, &global_cancel_col,
      &gres, &err);
  TALLY_CHECK_OK(rc, err);
  TALLY_CHECK(gres.cancelled == 1);
  TALLY_CHECK(gres.stop_reason == TALLY_STOP_CANCELLED);
  TALLY_CHECK(gres.generated_tokens >= 1);
  TALLY_CHECK(gres.generated_tokens < 7);
  tally_result_free(&gres);

  // Subsequent generation after global cancel succeeds cleanly (new epoch).
  tally_engine_clear_kv(engine);
  rc = tally_engine_generate(
      engine, suffix.data(), suffix.size(), strict_grammar.data(),
      strict_grammar.size(), 32, nullptr, nullptr, nullptr, &gres, &err);
  TALLY_CHECK(rc == TALLY_OK);
  TALLY_CHECK(gres.cached_prefix_tokens == 0);
  TALLY_CHECK(std::string(gres.text, gres.text_len) == "{\"a\":1}");
  tally_result_free(&gres);

  // 12. Process-level owner-epoch allocator, atomic create_with_owner, and
  //     zero-allocation one-shot extraction.
  const uint64_t ep1 = tally_alloc_owner_epoch();
  const uint64_t ep2 = tally_alloc_owner_epoch();
  TALLY_CHECK(ep1 != 0ULL && ep2 != 0ULL && ep2 > ep1);
  tally_engine_bind_owner_epoch(engine, ep1);
  TALLY_CHECK(tally_engine_destroy_for_epoch(0ULL) == -1);
  TALLY_CHECK(tally_engine_destroy_for_epoch(ep2) == 0);
  TALLY_CHECK(tally_active_engine_count() == 1);
  TALLY_CHECK(tally_engine_destroy_for_epoch(ep1) == 1);
  TALLY_CHECK(tally_active_engine_count() == 0);
  TALLY_CHECK(tally_engine_destroy_for_epoch(ep1) == 0);
  // Subsequent destroy of already-reclaimed handle is a safe no-op.
  tally_engine_destroy(engine);
  TALLY_CHECK(tally_active_engine_count() == 0);

  // Atomic create_with_owner registers owner_epoch before returning.
  const uint64_t ep3 = tally_alloc_owner_epoch();
  tally_engine* owned_engine = tally_engine_create_with_owner(&cfg, ep3, &err);
  TALLY_CHECK(owned_engine != nullptr);
  TALLY_CHECK(err == nullptr);
  TALLY_CHECK(tally_active_engine_count() == 1);
  TALLY_CHECK(tally_engine_destroy_for_epoch(ep3) == 1);
  TALLY_CHECK(tally_active_engine_count() == 0);
}

}  // namespace

int main(int argc, char** argv) {
  // 1. ABI version & atomic cancel flag helpers.
  TALLY_CHECK(tally_abi_version() == TALLY_BRIDGE_ABI_VERSION);
  int32_t flag = 0;
  TALLY_CHECK(tally_cancel_flag_get(&flag) == 0);
  tally_cancel_flag_set(&flag, 1);
  TALLY_CHECK(tally_cancel_flag_get(&flag) == 1);
  tally_cancel_flag_set(&flag, 0);
  TALLY_CHECK(tally_cancel_flag_get(&flag) == 0);
  tally_cancel_flag_set(nullptr, 1);
  TALLY_CHECK(tally_cancel_flag_get(nullptr) == 0);

  // 2. Default configuration contract.
  const tally_config defaults = tally_config_default();
  TALLY_CHECK(defaults.model_path == nullptr);
  TALLY_CHECK(defaults.n_ctx == 2048);
  TALLY_CHECK(defaults.n_batch == 512);
  TALLY_CHECK(defaults.n_ubatch == 256);
  TALLY_CHECK(defaults.n_threads >= 1);
  TALLY_CHECK(defaults.n_threads_batch >= 1);
  TALLY_CHECK(defaults.kv_cache_q8 == 1);
  TALLY_CHECK(defaults.flash_attn == 1);
  TALLY_CHECK(defaults.use_mmap == 1);
  TALLY_CHECK(defaults.min_available_memory_bytes == 450ULL * 1024ULL * 1024ULL);

  // 3. Available memory query & runtime info JSON.
  uint64_t avail_mem = 0;
  TALLY_CHECK(tally_query_available_memory(&avail_mem) == 1);
  TALLY_CHECK(avail_mem > 0);
  TALLY_CHECK(tally_available_memory_bytes() > 0);

  char* info_raw = tally_runtime_info();
  TALLY_CHECK(info_raw != nullptr);
  const std::string info(info_raw);
  tally_free_string(info_raw);
  TALLY_CHECK(info.find("\"abi_version\":2") != std::string::npos);
  TALLY_CHECK(info.find("\"backend_name\":") != std::string::npos);
  TALLY_CHECK(info.find("\"arch_abi\":") != std::string::npos);
  TALLY_CHECK(info.find("\"available_memory_known\":true") != std::string::npos);
  TALLY_CHECK(info.find("\"llama_cpp_tag\":\"b13718\"") != std::string::npos);

  // 4. Null / empty argument checks.
  char* err = nullptr;
  TALLY_CHECK(tally_engine_create(nullptr, &err) == nullptr);
  TALLY_CHECK(tally_last_error_code() == TALLY_ERR_INVALID_ARG);
  TALLY_CHECK(err != nullptr && std::strlen(err) > 0);
  tally_free_string(err);
  err = nullptr;

  tally_config empty_path_cfg = defaults;
  empty_path_cfg.model_path = "";
  TALLY_CHECK(tally_engine_create(&empty_path_cfg, &err) == nullptr);
  TALLY_CHECK(tally_last_error_code() == TALLY_ERR_INVALID_ARG);
  tally_free_string(err);
  err = nullptr;

  // 5. UTF-8 streaming scalar validation.
  test_utf8_streaming_sanitizer();

  // 6. Memory guard boundary tests (0, 449 MiB, 450 MiB, unknown, disabled).
  test_memory_guard_boundaries();

  // 7. Null handle safety.
  tally_prefix_stats pstats{};
  TALLY_CHECK(tally_engine_set_prefix(nullptr, "sys", 3, "h", 1, nullptr,
                                      &pstats, &err) == TALLY_ERR_INVALID_ARG);
  tally_free_string(err);
  err = nullptr;

  tally_generate_result gres{};
  TALLY_CHECK(tally_engine_generate(nullptr, "usr", 3, nullptr, 0, 16, nullptr,
                                    nullptr, nullptr, &gres,
                                    &err) == TALLY_ERR_INVALID_ARG);
  tally_free_string(err);
  err = nullptr;

  tally_engine_clear_kv(nullptr);
  tally_engine_destroy(nullptr);
  tally_free_string(nullptr);
  tally_result_free(nullptr);
  tally_result_free(&gres);

  // 8. Full end-to-end real llama.cpp test when tiny test GGUF path is passed
  // via CLI arg or TALLY_TEST_GGUF_PATH env var. When TALLY_REQUIRE_REAL_GGUF=1
  // (set in CI), missing the GGUF fixture is a hard test failure.
  const char* test_gguf =
      (argc > 1 && argv[1][0] != '\0') ? argv[1]
                                       : std::getenv("TALLY_TEST_GGUF_PATH");
  const char* require_gguf = std::getenv("TALLY_REQUIRE_REAL_GGUF");
  const bool must_run_gguf =
      (require_gguf != nullptr && std::strcmp(require_gguf, "1") == 0);
  bool real_gguf_ran = false;
  if (test_gguf != nullptr && test_gguf[0] != '\0') {
    test_real_tiny_gguf(test_gguf);
    real_gguf_ran = true;
  } else if (must_run_gguf) {
    std::fprintf(stderr,
                 "FAIL: TALLY_REQUIRE_REAL_GGUF=1 but TALLY_TEST_GGUF_PATH is "
                 "unset or empty\n");
    return 1;
  }
  if (must_run_gguf) {
    TALLY_CHECK(real_gguf_ran);
  }

  TALLY_CHECK(g_checks_executed >= 40);
  std::printf("tally_bridge_test: ALL %d CHECKS PASSED (avail_mem=%llu MiB%s)\n",
              g_checks_executed,
              static_cast<unsigned long long>(avail_mem / (1024ULL * 1024ULL)),
              real_gguf_ran ? ", real_gguf=YES" : "");
  return 0;
}
