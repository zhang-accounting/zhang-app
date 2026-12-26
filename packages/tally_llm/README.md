# tally_llm

Thin C-ABI FFI plugin wrapping `ggml-org/llama.cpp` for on-device Tally transaction parsing.

## Upstream llama.cpp Pin

- Tag: `b13718`
- Commit: `5595b906da7fe0e9b60bdfa70ad657db6ca9e230`
- Tarball SHA-256: `d8074b0021710f6e362d3432ab148286c6680ebe7bc4f85f78334109cedebc5a`

The upstream `llama.cpp` sources are **not** committed to this repository. Instead:

- **Android (Gradle + CMake + NDK 28.2)**: `native/CMakeLists.txt` uses `TALLY_LLAMA_CPP_DIR` if pre-populated (e.g. via CI cache or `scripts/fetch_llama_cpp.sh`), and otherwise downloads and SHA-256 verifies the pinned tarball via CMake `FetchContent`. Only `arm64-v8a` is built, with 16 KB ELF page alignment (`-Wl,-z,max-page-size=16384`).
- **iOS (SwiftPM, zero CocoaPods, iOS 15.0+)**: Run `scripts/build_ios_xcframework.sh` (automated and cached in GitHub Actions) to build `ios/tally_llm/Frameworks/tally_llm_native.xcframework` with Metal GPU offload (`GGML_METAL=ON`, `GGML_METAL_EMBED_LIBRARY=ON`) and Accelerate (`GGML_ACCELERATE=ON`).
- **Linux host tests**: Run CMake on `native/` with `-DTALLY_BUILD_TESTS=ON` to build `libtally_llm.so` and run both the C-ABI unit tests (`tally_bridge_test`) and Dart FFI integration tests.
