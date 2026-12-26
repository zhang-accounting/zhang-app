#!/usr/bin/env bash
set -euo pipefail

# Downloads and SHA-256 verifies the pinned upstream ggml-org/llama.cpp source
# archive into a deterministic cache directory so Android, iOS, and Linux builds
# share the exact same upstream sources without committing them to git.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
VERSION_FILE="${PKG_DIR}/native/llama_cpp_version.cmake"

parse_cmake_var() {
  local key="$1"
  sed -nE "s/^set\\(${key} \"([^\"]+)\"\\)$/\\1/p" "${VERSION_FILE}" | head -n1
}

TAG="$(parse_cmake_var TALLY_LLAMA_CPP_TAG)"
COMMIT="$(parse_cmake_var TALLY_LLAMA_CPP_COMMIT)"
EXPECTED_SHA256="$(parse_cmake_var TALLY_LLAMA_CPP_TARBALL_SHA256)"
URL="https://github.com/ggml-org/llama.cpp/archive/${COMMIT}.tar.gz"

DEST_DIR="${1:-${PKG_DIR}/native/.llama-cpp-cache/llama.cpp-${COMMIT}}"
STAMP_FILE="${DEST_DIR}/.tally_verified_${EXPECTED_SHA256}"

if [[ -f "${STAMP_FILE}" && -f "${DEST_DIR}/CMakeLists.txt" ]]; then
  echo "${DEST_DIR}"
  exit 0
fi

CACHE_ROOT="$(dirname "${DEST_DIR}")"
mkdir -p "${CACHE_ROOT}"

TMP_TAR="${CACHE_ROOT}/llama-${TAG}-${COMMIT}.tar.gz.tmp"
TMP_EXTRACT="${CACHE_ROOT}/extract-${COMMIT}.tmp"
trap 'rm -rf "${TMP_TAR}" "${TMP_EXTRACT}"' EXIT

echo "Fetching llama.cpp ${TAG} (${COMMIT})..." >&2
curl -fsSL --retry 3 --retry-delay 2 "${URL}" -o "${TMP_TAR}"

if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL_SHA256="$(sha256sum "${TMP_TAR}" | awk '{print $1}')"
elif command -v shasum >/dev/null 2>&1; then
  ACTUAL_SHA256="$(shasum -a 256 "${TMP_TAR}" | awk '{print $1}')"
else
  echo "Error: neither sha256sum nor shasum is installed" >&2
  exit 1
fi

if [[ "${ACTUAL_SHA256}" != "${EXPECTED_SHA256}" ]]; then
  echo "Error: SHA-256 mismatch for llama.cpp ${TAG}" >&2
  echo "  expected: ${EXPECTED_SHA256}" >&2
  echo "  actual:   ${ACTUAL_SHA256}" >&2
  exit 1
fi

rm -rf "${TMP_EXTRACT}" "${DEST_DIR}"
mkdir -p "${TMP_EXTRACT}"
tar -xzf "${TMP_TAR}" -C "${TMP_EXTRACT}"

EXTRACTED_DIR="$(find "${TMP_EXTRACT}" -mindepth 1 -maxdepth 1 -type d | head -n1)"
if [[ -z "${EXTRACTED_DIR}" || ! -f "${EXTRACTED_DIR}/CMakeLists.txt" ]]; then
  echo "Error: extracted archive missing CMakeLists.txt" >&2
  exit 1
fi

mv "${EXTRACTED_DIR}" "${DEST_DIR}"
touch "${STAMP_FILE}"
echo "${DEST_DIR}"
