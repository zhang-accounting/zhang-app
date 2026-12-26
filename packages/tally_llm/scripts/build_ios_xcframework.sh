#!/usr/bin/env bash
set -euo pipefail

# Builds tally_llm_native.xcframework (iOS 15.0+, arm64 device with Metal GPU +
# precompiled default.metallib + Accelerate, plus optional iOS Simulator CPU
# fallback) for SwiftPM consumption with zero CocoaPods.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
NATIVE_DIR="${PKG_DIR}/native"
IOS_MIN_OS="15.0"
INCLUDE_SIM="true"

for arg in "$@"; do
  case "${arg}" in
    --device-only) INCLUDE_SIM="false" ;;
    --with-sim) INCLUDE_SIM="true" ;;
    *)
      echo "Unknown argument: ${arg}" >&2
      exit 1
      ;;
  esac
done

LLAMA_DIR="${TALLY_LLAMA_CPP_DIR:-$("${SCRIPT_DIR}/fetch_llama_cpp.sh")}"
WORK_DIR="${TALLY_IOS_BUILD_DIR:-${PKG_DIR}/build/ios_xcframework}"
OUT_XCFW="${PKG_DIR}/ios/tally_llm/Frameworks/tally_llm_native.xcframework"

JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
# Use -Os with line-table debug info on host C++ control/model-loading code so
# the iOS IPA delta stays compact (< 4 MB) while precompiled Metal GPU shaders
# and Apple Accelerate BLAS kernels run at full speed.
COMMON_FLAGS="-Os -gline-tables-only -Wno-macro-redefined -Wno-shorten-64-to-32 -Wno-unused-command-line-argument"

mkdir -p "${WORK_DIR}"
EXPORTS_FILE="${WORK_DIR}/tally_exports_darwin.txt"
cat > "${EXPORTS_FILE}" <<'EOF'
_tally_abi_version
_tally_last_error_code
_tally_config_default
_tally_cancel_flag_set
_tally_cancel_flag_get
_tally_signal_global_cancel
_tally_query_available_memory
_tally_available_memory_bytes
_tally_alloc_owner_epoch
_tally_engine_create
_tally_engine_create_with_owner
_tally_engine_set_prefix
_tally_engine_generate
_tally_engine_clear_kv
_tally_engine_destroy
_tally_engine_bind_owner_epoch
_tally_engine_destroy_for_epoch
_tally_active_engine_count
_tally_runtime_info
_tally_free_string
_tally_result_free
EOF

build_slice() {
  local slice="$1"       # ios-device | ios-sim
  local sdk="$2"         # iphoneos | iphonesimulator
  local archs="$3"       # arm64 | arm64;x86_64
  local metal_on="$4"    # ON | OFF
  local is_sim="$5"      # false | true

  local bdir="${WORK_DIR}/build-${slice}"
  rm -rf "${bdir}"

  echo "==> Configuring CMake for ${slice} (iOS ${IOS_MIN_OS}, Metal=${metal_on})..."
  cmake -B "${bdir}" -G Xcode \
    -DTALLY_BUILD_STATIC=ON \
    -DTALLY_BUILD_TESTS=OFF \
    -DTALLY_LLAMA_CPP_DIR="${LLAMA_DIR}" \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="${IOS_MIN_OS}" \
    -DCMAKE_OSX_SYSROOT="${sdk}" \
    -DCMAKE_OSX_ARCHITECTURES="${archs}" \
    -DCMAKE_XCODE_ATTRIBUTE_SUPPORTED_PLATFORMS="${sdk}" \
    -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_REQUIRED=NO \
    -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO \
    -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGN_IDENTITY="" \
    -DCMAKE_XCODE_ATTRIBUTE_DEBUG_INFORMATION_FORMAT="dwarf-with-dsym" \
    -DCMAKE_XCODE_ATTRIBUTE_GCC_GENERATE_DEBUGGING_SYMBOLS=YES \
    -DCMAKE_XCODE_ATTRIBUTE_COPY_PHASE_STRIP=NO \
    -DCMAKE_XCODE_ATTRIBUTE_STRIP_INSTALLED_PRODUCT=NO \
    -DGGML_METAL="${metal_on}" \
    -DGGML_METAL_EMBED_LIBRARY=OFF \
    -DGGML_METAL_TARGET_OS=ios \
    -DGGML_ACCELERATE=ON \
    -DGGML_BLAS=ON \
    -DGGML_BLAS_VENDOR=Apple \
    -DGGML_LLAMAFILE=OFF \
    -DCMAKE_C_FLAGS="${COMMON_FLAGS}" \
    -DCMAKE_CXX_FLAGS="${COMMON_FLAGS}" \
    -S "${NATIVE_DIR}"

  echo "==> Building ${slice}..."
  if [[ "${metal_on}" == "ON" ]]; then
    cmake --build "${bdir}" --config Release --target tally_llm --target ggml-metal-lib -j "${JOBS}" -- -quiet
  else
    cmake --build "${bdir}" --config Release --target tally_llm -j "${JOBS}" -- -quiet
  fi

  # Collect all built static archives (libtally_llm, libllama, libggml*, etc.)
  local -a archives=()
  while IFS= read -r lib; do
    archives+=("${lib}")
  done < <(find "${bdir}" -name '*.a' -type f | sort)

  if [[ "${#archives[@]}" -eq 0 ]]; then
    echo "Error: no static archives produced for ${slice}" >&2
    exit 1
  fi

  local fw_dir="${bdir}/framework/tally_llm_native.framework"
  mkdir -p "${fw_dir}/Headers" "${fw_dir}/Modules" "${bdir}/temp" "${bdir}/dSYMs"
  cp "${NATIVE_DIR}/tally_bridge.h" "${fw_dir}/Headers/tally_bridge.h"

  # Package precompiled Metal shader library (default.metallib + optional
  # ggml-tensor.metallib on SDK >= 26) directly inside tally_llm_native.framework
  # where ggml-metal locates it via [NSBundle bundleForClass:[GGMLMetalClass class]].
  if [[ "${metal_on}" == "ON" ]]; then
    local default_metallib
    default_metallib="$(find "${bdir}" -name 'default.metallib' -type f | head -n1)"
    if [[ -z "${default_metallib}" || ! -s "${default_metallib}" ]]; then
      echo "Error: precompiled default.metallib was not generated for ${slice}" >&2
      exit 1
    fi
    cp "${default_metallib}" "${fw_dir}/default.metallib"
    ls -lh "${fw_dir}/default.metallib"

    local tensor_metallib
    tensor_metallib="$(find "${bdir}" -name 'ggml-tensor.metallib' -type f | head -n1)"
    if [[ -n "${tensor_metallib}" && -s "${tensor_metallib}" ]]; then
      cp "${tensor_metallib}" "${fw_dir}/ggml-tensor.metallib"
      ls -lh "${fw_dir}/ggml-tensor.metallib"
    fi
  fi

  local metal_link=""
  if [[ "${metal_on}" == "ON" ]]; then
    metal_link='  link framework "Metal"'
  fi

  cat > "${fw_dir}/Modules/module.modulemap" <<EOF
framework module tally_llm_native {
  umbrella header "tally_bridge.h"
  export *
  module * { export * }
  link "c++"
  link framework "Foundation"
  link framework "Accelerate"
${metal_link}
}
EOF

  local supported_platform="iPhoneOS"
  local platform_name="iphoneos"
  if [[ "${is_sim}" == "true" ]]; then
    supported_platform="iPhoneSimulator"
    platform_name="iphonesimulator"
  fi

  cat > "${fw_dir}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>tally_llm_native</string>
  <key>CFBundleIdentifier</key>
  <string>com.zhangaccounting.tally-llm-native</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>tally_llm_native</string>
  <key>CFBundlePackageType</key>
  <string>FMWK</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>MinimumOSVersion</key>
  <string>${IOS_MIN_OS}</string>
  <key>CFBundleSupportedPlatforms</key>
  <array>
    <string>${supported_platform}</string>
  </array>
  <key>DTPlatformName</key>
  <string>${platform_name}</string>
  <key>UIDeviceFamily</key>
  <array>
    <integer>1</integer>
    <integer>2</integer>
  </array>
</dict>
</plist>
EOF

  xcrun libtool -static -o "${bdir}/temp/combined.a" "${archives[@]}" 2>/dev/null

  local -a arch_flags=()
  local IFS=';'
  for a in ${archs}; do
    arch_flags+=(-arch "${a}")
  done
  unset IFS

  local min_flag="-mios-version-min=${IOS_MIN_OS}"
  local -a fw_links=(-framework Foundation -framework Accelerate)
  if [[ "${metal_on}" == "ON" ]]; then
    fw_links+=(-framework Metal)
  fi
  if [[ "${is_sim}" == "true" ]]; then
    min_flag="-mios-simulator-version-min=${IOS_MIN_OS}"
  fi

  local out_bin="${fw_dir}/tally_llm_native"
  echo "==> Linking dynamic framework for ${slice}..."
  xcrun -sdk "${sdk}" clang++ -dynamiclib \
    -isysroot "$(xcrun --sdk "${sdk}" --show-sdk-path)" \
    "${arch_flags[@]}" \
    "${min_flag}" \
    -Wl,-force_load,"${bdir}/temp/combined.a" \
    -Wl,-dead_strip \
    -Wl,-exported_symbols_list,"${EXPORTS_FILE}" \
    "${fw_links[@]}" \
    -install_name "@rpath/tally_llm_native.framework/tally_llm_native" \
    -o "${out_bin}"

  if [[ "${is_sim}" == "false" ]] && xcrun -f vtool >/dev/null 2>&1; then
    xcrun vtool -set-build-version ios "${IOS_MIN_OS}" "${IOS_MIN_OS}" -replace \
      -output "${out_bin}" "${out_bin}"
  fi

  xcrun dsymutil "${out_bin}" -o "${bdir}/dSYMs/tally_llm_native.dSYM"
  xcrun strip -S -x "${out_bin}" -o "${bdir}/temp/stripped"
  mv "${bdir}/temp/stripped" "${out_bin}"
  rm -rf "${out_bin}.dSYM" "${bdir}/temp"

  ls -lh "${out_bin}"
}

build_slice "ios-device" "iphoneos" "arm64" "ON" "false"

XCFW_ARGS=(
  -framework "${WORK_DIR}/build-ios-device/framework/tally_llm_native.framework"
  -debug-symbols "${WORK_DIR}/build-ios-device/dSYMs/tally_llm_native.dSYM"
)

if [[ "${INCLUDE_SIM}" == "true" ]]; then
  build_slice "ios-sim" "iphonesimulator" "arm64" "OFF" "true"
  XCFW_ARGS+=(
    -framework "${WORK_DIR}/build-ios-sim/framework/tally_llm_native.framework"
    -debug-symbols "${WORK_DIR}/build-ios-sim/dSYMs/tally_llm_native.dSYM"
  )
fi

rm -rf "${OUT_XCFW}"
mkdir -p "$(dirname "${OUT_XCFW}")"
xcrun xcodebuild -create-xcframework "${XCFW_ARGS[@]}" -output "${OUT_XCFW}"
echo "==> Created ${OUT_XCFW}"
