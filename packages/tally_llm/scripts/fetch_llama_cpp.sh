#!/usr/bin/env bash
set -euo pipefail

# Downloads, SHA-256 verifies, and atomically publishes the pinned upstream
# ggml-org/llama.cpp archive.
#
# Supply-chain & concurrency guarantees:
# - Validates version file keys strictly (unique match + format regex).
# - Caches the compressed tarball archive and ALWAYS verifies its SHA-256 on
#   every invocation before extracting into an immutable content-addressed
#   release directory.
# - Verifies a full-tree SHA-256 manifest (.tally_manifest.sha256) plus core
#   source paths before reusing any cached tree; missing or mutated files
#   trigger an automatic clean re-extraction from the verified archive.
# - Publishes DEST_DIR via an atomic rename(2) symlink switch so concurrent
#   readers never observe DEST_DIR disappearing mid-build and existing readers
#   on prior immutable releases remain intact.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
VERSION_FILE="${TALLY_LLAMA_VERSION_FILE:-${PKG_DIR}/native/llama_cpp_version.cmake}"

parse_unique_cmake_var() {
  local key="$1"
  local pattern="$2"
  local matches count val
  matches="$(sed -nE "s/^set\\(${key} \"([^\"]+)\"\\)$/\\1/p" "${VERSION_FILE}")"
  count="$(printf '%s\n' "${matches}" | grep -c . || true)"
  if [[ "${count}" -ne 1 ]]; then
    echo "Error: expected exactly 1 definition of ${key} in ${VERSION_FILE}, found ${count}" >&2
    exit 1
  fi
  val="${matches}"
  if ! printf '%s' "${val}" | grep -Eq "${pattern}"; then
    echo "Error: invalid format for ${key}: '${val}'" >&2
    exit 1
  fi
  printf '%s' "${val}"
}

compute_sha256() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${file}" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${file}" | awk '{print $1}'
  else
    echo "Error: neither sha256sum nor shasum is installed" >&2
    exit 1
  fi
}

generate_tree_manifest() {
  local root="$1"
  local manifest="$2"
  (
    cd "${root}"
    if command -v sha256sum >/dev/null 2>&1; then
      find . -type f ! -name "${STAMP_NAME}" ! -name ".tally_manifest.sha256" -exec sha256sum {} + > "${manifest}"
    else
      find . -type f ! -name "${STAMP_NAME}" ! -name ".tally_manifest.sha256" -exec shasum -a 256 {} + > "${manifest}"
    fi
  )
}

verify_tree_manifest() {
  local root="$1"
  local manifest="${root}/.tally_manifest.sha256"
  [[ -d "${root}" && -f "${root}/${STAMP_NAME}" && -s "${manifest}" ]] || return 1
  [[ -f "${root}/CMakeLists.txt" && -f "${root}/include/llama.h" && -f "${root}/src/llama.cpp" && -f "${root}/ggml/CMakeLists.txt" && -f "${root}/ggml/include/ggml.h" ]] || return 1
  (
    cd "${root}"
    if command -v sha256sum >/dev/null 2>&1; then
      sha256sum -c --quiet "${manifest}" >/dev/null 2>&1
    else
      shasum -a 256 -c -q "${manifest}" >/dev/null 2>&1
    fi
  )
}

atomic_replace_symlink() {
  local tmp_link="$1"
  local dest_link="$2"
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os, sys; os.replace(sys.argv[1], sys.argv[2])' "${tmp_link}" "${dest_link}"
  elif mv -Tf "${tmp_link}" "${dest_link}" 2>/dev/null; then
    :
  else
    ln -sfn "$(readlink "${tmp_link}")" "${dest_link}"
    rm -f "${tmp_link}"
  fi
}

FORCE_EXTRACT="false"
DEST_ARG=""
for arg in "$@"; do
  case "${arg}" in
    --force-extract) FORCE_EXTRACT="true" ;;
    *)
      if [[ -z "${DEST_ARG}" ]]; then
        DEST_ARG="${arg}"
      else
        echo "Error: unexpected argument '${arg}'" >&2
        exit 1
      fi
      ;;
  esac
done

TAG="$(parse_unique_cmake_var TALLY_LLAMA_CPP_TAG '^b[0-9]+$')"
COMMIT="$(parse_unique_cmake_var TALLY_LLAMA_CPP_COMMIT '^[0-9a-f]{40}$')"
EXPECTED_SHA256="$(parse_unique_cmake_var TALLY_LLAMA_CPP_TARBALL_SHA256 '^[0-9a-f]{64}$')"
URL="${TALLY_LLAMA_DOWNLOAD_URL:-https://github.com/ggml-org/llama.cpp/archive/${COMMIT}.tar.gz}"

CACHE_ROOT="${TALLY_LLAMA_CACHE_DIR:-${PKG_DIR}/native/.llama-cpp-cache}"
ARCHIVE_PATH="${CACHE_ROOT}/llama.cpp-${COMMIT}.tar.gz"
DEST_DIR="${DEST_ARG:-${CACHE_ROOT}/llama.cpp-${COMMIT}}"
DEST_PARENT="$(dirname "${DEST_DIR}")"
RELEASES_DIR="${DEST_PARENT}/.llama-releases"
STAMP_NAME=".tally_verified_${COMMIT}_${EXPECTED_SHA256}"

mkdir -p "${CACHE_ROOT}" "${DEST_PARENT}" "${RELEASES_DIR}"

LOCK_DIR="${CACHE_ROOT}/.lock-${COMMIT}"
LOCK_ACQUIRED="false"
TMP_TAR=""
TMP_EXTRACT=""
TMP_LINK=""

cleanup() {
  if [[ -n "${TMP_TAR}" && -e "${TMP_TAR}" ]]; then
    rm -f "${TMP_TAR}"
  fi
  if [[ -n "${TMP_EXTRACT}" && -d "${TMP_EXTRACT}" ]]; then
    rm -rf "${TMP_EXTRACT}"
  fi
  if [[ -n "${TMP_LINK}" && -L "${TMP_LINK}" ]]; then
    rm -f "${TMP_LINK}"
  fi
  if [[ "${LOCK_ACQUIRED}" == "true" ]]; then
    rmdir "${LOCK_DIR}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# Wait up to 120 seconds for concurrent fetcher lock.
for _ in $(seq 1 240); do
  if mkdir "${LOCK_DIR}" 2>/dev/null; then
    LOCK_ACQUIRED="true"
    break
  fi
  sleep 0.5
done
if [[ "${LOCK_ACQUIRED}" != "true" ]]; then
  echo "Error: timed out waiting for fetch lock ${LOCK_DIR}" >&2
  exit 1
fi

# Always verify the cached archive SHA-256 before trusting it.
ARCHIVE_OK="false"
if [[ -f "${ARCHIVE_PATH}" ]]; then
  ACTUAL_SHA256="$(compute_sha256 "${ARCHIVE_PATH}")"
  if [[ "${ACTUAL_SHA256}" == "${EXPECTED_SHA256}" ]]; then
    ARCHIVE_OK="true"
  else
    echo "Warning: cached archive failed SHA-256 verification; re-downloading..." >&2
    rm -f "${ARCHIVE_PATH}"
  fi
fi

if [[ "${ARCHIVE_OK}" != "true" ]]; then
  TMP_TAR="$(mktemp "${CACHE_ROOT}/llama-${TAG}-${COMMIT}.XXXXXX.tar.gz")"
  echo "Fetching llama.cpp ${TAG} (${COMMIT})..." >&2
  curl -fsSL --retry 3 --retry-delay 2 "${URL}" -o "${TMP_TAR}"
  ACTUAL_SHA256="$(compute_sha256 "${TMP_TAR}")"
  if [[ "${ACTUAL_SHA256}" != "${EXPECTED_SHA256}" ]]; then
    echo "Error: SHA-256 mismatch for llama.cpp ${TAG}" >&2
    echo "  expected: ${EXPECTED_SHA256}" >&2
    echo "  actual:   ${ACTUAL_SHA256}" >&2
    exit 1
  fi
  mv -f "${TMP_TAR}" "${ARCHIVE_PATH}"
  TMP_TAR=""
fi

if [[ "${FORCE_EXTRACT}" != "true" ]] && verify_tree_manifest "${DEST_DIR}"; then
  echo "${DEST_DIR}"
  exit 0
fi

# Extract into a private temporary directory, verify core structure, record a
# full-tree SHA-256 manifest, publish as an immutable release directory, and
# atomically flip the DEST_DIR symlink so concurrent readers never see DEST_DIR
# disappear and existing readers keep their immutable release intact.
TMP_EXTRACT="$(mktemp -d "${RELEASES_DIR}/extract-${COMMIT}.XXXXXX")"
tar -xzf "${ARCHIVE_PATH}" -C "${TMP_EXTRACT}"

EXTRACTED_DIR="$(find "${TMP_EXTRACT}" -mindepth 1 -maxdepth 1 -type d | head -n1)"
if [[ -z "${EXTRACTED_DIR}" || ! -f "${EXTRACTED_DIR}/CMakeLists.txt" || ! -f "${EXTRACTED_DIR}/include/llama.h" || ! -f "${EXTRACTED_DIR}/src/llama.cpp" || ! -f "${EXTRACTED_DIR}/ggml/CMakeLists.txt" || ! -f "${EXTRACTED_DIR}/ggml/include/ggml.h" ]]; then
  echo "Error: extracted archive missing expected llama.cpp sources" >&2
  exit 1
fi

generate_tree_manifest "${EXTRACTED_DIR}" "${EXTRACTED_DIR}/.tally_manifest.sha256"
printf '%s %s\n' "${COMMIT}" "${EXPECTED_SHA256}" > "${EXTRACTED_DIR}/${STAMP_NAME}"

RELEASE_SUFFIX="$(basename "${TMP_EXTRACT}" | sed 's/^extract-//')"
IMMUTABLE_DIR="${RELEASES_DIR}/llama.cpp-${RELEASE_SUFFIX}"
mv "${EXTRACTED_DIR}" "${IMMUTABLE_DIR}"

TMP_LINK="$(mktemp -u "${DEST_PARENT}/.llama-link-${COMMIT}.XXXXXX")"
ln -s "${IMMUTABLE_DIR}" "${TMP_LINK}"

# Migrate any legacy non-symlink directory without removing it out from under
# active readers.
if [[ -e "${DEST_DIR}" && ! -L "${DEST_DIR}" ]]; then
  mv "${DEST_DIR}" "${RELEASES_DIR}/legacy-${RELEASE_SUFFIX}"
fi

atomic_replace_symlink "${TMP_LINK}" "${DEST_DIR}"
TMP_LINK=""

echo "${DEST_DIR}"
