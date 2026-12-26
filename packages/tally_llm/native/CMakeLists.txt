cmake_minimum_required(VERSION 3.18)
project(tally_llm LANGUAGES C CXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

include("${CMAKE_CURRENT_SOURCE_DIR}/llama_cpp_version.cmake")

option(TALLY_BUILD_STATIC "Build tally_llm as a static library (for Apple XCFramework)" OFF)
option(TALLY_BUILD_TESTS "Build native C-ABI unit tests" OFF)

# Optional pre-fetched llama.cpp source tree (e.g. verified by fetch_llama_cpp.sh).
set(TALLY_LLAMA_CPP_DIR "" CACHE PATH "Path to pre-fetched llama.cpp source tree")
if (NOT TALLY_LLAMA_CPP_DIR AND DEFINED ENV{TALLY_LLAMA_CPP_DIR})
  set(TALLY_LLAMA_CPP_DIR "$ENV{TALLY_LLAMA_CPP_DIR}")
endif()

# Strip all unnecessary llama.cpp components to keep mobile binaries lean.
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_COMMON OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_SERVER OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_APP OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_MTMD OFF CACHE BOOL "" FORCE)
set(LLAMA_OPENSSL OFF CACHE BOOL "" FORCE)
set(LLAMA_CURL OFF CACHE BOOL "" FORCE)
set(LLAMA_ALL_WARNINGS OFF CACHE BOOL "" FORCE)

set(GGML_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(GGML_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(GGML_ALL_WARNINGS OFF CACHE BOOL "" FORCE)
set(GGML_NATIVE OFF CACHE BOOL "" FORCE)
set(GGML_OPENMP OFF CACHE BOOL "" FORCE)
set(GGML_VULKAN OFF CACHE BOOL "" FORCE)
set(GGML_CUDA OFF CACHE BOOL "" FORCE)
set(GGML_OPENCL OFF CACHE BOOL "" FORCE)
set(GGML_RPC OFF CACHE BOOL "" FORCE)
set(GGML_BACKEND_DL OFF CACHE BOOL "" FORCE)

if (APPLE)
  # iOS device enables Metal + precompiled default.metallib (GGML_METAL_EMBED_LIBRARY=OFF
  # avoids embedding raw .metal source and eliminates first-launch shader compile
  # stutter) + Accelerate; iOS Simulator callers override GGML_METAL=OFF for CPU.
  if (NOT DEFINED GGML_METAL)
    set(GGML_METAL ON CACHE BOOL "" FORCE)
  endif()
  set(GGML_METAL_EMBED_LIBRARY OFF CACHE BOOL "" FORCE)
  if (GGML_METAL)
    set(GGML_METAL_NDEBUG ON CACHE BOOL "" FORCE)
  endif()
  set(GGML_ACCELERATE ON CACHE BOOL "" FORCE)
  set(GGML_BLAS ON CACHE BOOL "" FORCE)
  set(GGML_BLAS_VENDOR "Apple" CACHE STRING "" FORCE)
  # iOS uses Metal GPU + Apple Accelerate BLAS; disable large CPU llamafile
  # SGEMM templates to keep the XCFramework and IPA footprint compact.
  set(GGML_LLAMAFILE OFF CACHE BOOL "" FORCE)
else()
  set(GGML_METAL OFF CACHE BOOL "" FORCE)
  set(GGML_METAL_EMBED_LIBRARY OFF CACHE BOOL "" FORCE)
  set(GGML_ACCELERATE OFF CACHE BOOL "" FORCE)
  set(GGML_BLAS OFF CACHE BOOL "" FORCE)
  # Android arm64-v8a guarantees Armv8.0 only (no mandatory dotprod/i8mm).
  # Keep GGML_NATIVE=OFF and baseline armv8-a so older arm64-v8a SoCs never
  # crash with SIGILL.
  if (ANDROID AND CMAKE_ANDROID_ARCH_ABI STREQUAL "arm64-v8a")
    set(GGML_CPU_ARM_ARCH "armv8-a" CACHE STRING "" FORCE)
  endif()
endif()

if (TALLY_LLAMA_CPP_DIR AND EXISTS "${TALLY_LLAMA_CPP_DIR}/CMakeLists.txt")
  message(STATUS "tally_llm: using pre-fetched llama.cpp at ${TALLY_LLAMA_CPP_DIR}")
  add_subdirectory("${TALLY_LLAMA_CPP_DIR}" "${CMAKE_CURRENT_BINARY_DIR}/llama.cpp" EXCLUDE_FROM_ALL)
  set(TALLY_LLAMA_SOURCE_DIR "${TALLY_LLAMA_CPP_DIR}")
else()
  include(FetchContent)
  message(STATUS "tally_llm: fetching pinned llama.cpp ${TALLY_LLAMA_CPP_TAG} (${TALLY_LLAMA_CPP_COMMIT})")
  FetchContent_Declare(
    llama_cpp
    URL "${TALLY_LLAMA_CPP_TARBALL_URL}"
    URL_HASH "SHA256=${TALLY_LLAMA_CPP_TARBALL_SHA256}"
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE
  )
  FetchContent_MakeAvailable(llama_cpp)
  set(TALLY_LLAMA_SOURCE_DIR "${llama_cpp_SOURCE_DIR}")
endif()

if (TALLY_BUILD_STATIC)
  add_library(tally_llm STATIC
    "${CMAKE_CURRENT_SOURCE_DIR}/tally_bridge.cpp"
  )
else()
  add_library(tally_llm SHARED
    "${CMAKE_CURRENT_SOURCE_DIR}/tally_bridge.cpp"
  )
endif()

target_include_directories(tally_llm
  PUBLIC
    "${CMAKE_CURRENT_SOURCE_DIR}"
  PRIVATE
    "${TALLY_LLAMA_SOURCE_DIR}/include"
    "${TALLY_LLAMA_SOURCE_DIR}/ggml/include"
)

if (APPLE AND GGML_METAL)
  set(TALLY_HAS_METAL_VALUE 1)
else()
  set(TALLY_HAS_METAL_VALUE 0)
endif()

target_compile_definitions(tally_llm PRIVATE
  TALLY_LLAMA_CPP_TAG="${TALLY_LLAMA_CPP_TAG}"
  TALLY_HAS_METAL=${TALLY_HAS_METAL_VALUE}
)

if (TALLY_BUILD_TESTS)
  target_compile_definitions(tally_llm PRIVATE TALLY_ENABLE_TEST_HOOKS=1)
endif()

target_link_libraries(tally_llm PRIVATE llama ggml)

if (NOT APPLE)
  target_compile_options(tally_llm PRIVATE
    -O3
    -ffunction-sections
    -fdata-sections
    -fvisibility=hidden
  )
  target_link_options(tally_llm PRIVATE
    -Wl,--gc-sections
    -Wl,--version-script=${CMAKE_CURRENT_SOURCE_DIR}/tally_exports.map
  )
endif()

if (ANDROID)
  # Mandatory 16 KB ELF LOAD segment alignment for Android targetSdk 36+.
  target_link_options(tally_llm PRIVATE
    -Wl,-z,max-page-size=16384
    -Wl,-z,common-page-size=16384
  )
  find_library(ANDROID_LOG_LIB log)
  if (ANDROID_LOG_LIB)
    target_link_libraries(tally_llm PRIVATE ${ANDROID_LOG_LIB})
  endif()
endif()

if (TALLY_BUILD_TESTS AND NOT TALLY_BUILD_STATIC)
  enable_testing()
  add_executable(tally_bridge_test
    "${CMAKE_CURRENT_SOURCE_DIR}/tests/tally_bridge_test.cpp"
  )
  target_include_directories(tally_bridge_test PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}"
  )
  target_link_libraries(tally_bridge_test PRIVATE tally_llm)
  set_target_properties(tally_bridge_test PROPERTIES
    BUILD_RPATH "$ORIGIN"
  )
  add_test(NAME tally_bridge_test COMMAND tally_bridge_test)
endif()
