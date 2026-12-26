#!/usr/bin/env bash
set -euo pipefail

# Downloads, SHA-256 verifies, and atomically publishes the pinned upstream
# ggml-org/llama.cpp archive.
#
# Supply-chain & concurrency guarantees:
# - Normalizes all paths to absolute paths before any directory changes.
# - Validates version file keys strictly (unique match + format regex).
# - Caches the compressed tarball archive and ALWAYS verifies its SHA-256 on
#   every invocation.
# - Verifies the extracted tree directly against the SHA-256-verified archive
#   (all directories, regular-file SHA-256 digests, and symlink targets) via
#   verify_llama_tree.py; any missing, extra, mutated, or retargeted entry
#   triggers automatic clean re-extraction.
# - Publishes into immutable release directories and flips symlinks exclusively
#   via atomic POSIX rename(2) (`os.replace`); refuses non-atomic fallbacks and
#   NEVER moves or deletes a pre-existing real directory out from under active
#   readers.

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: python3 is required for archive-derived verification and atomic publication" >&2
  exit 1
fi

abs_path() {
  python3 -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$1"
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
VERIFY_TREE_SCRIPT="${SCRIPT_DIR}/verify_llama_tree.py"
VERSION_FILE="$(abs_path "${TALLY_LLAMA_VERSION_FILE:-${PKG_DIR}/native/llama_cpp_version.cmake}")"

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
    python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "${file}"
  fi
}

atomic_replace_symlink() {
  local tmp_link="$1"
  local dest_link="$2"
  python3 -c 'import os, sys; os.replace(sys.argv[1], sys.argv[2])' "${tmp_link}" "${dest_link}"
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

CACHE_ROOT="$(abs_path "${TALLY_LLAMA_CACHE_DIR:-${PKG_DIR}/native/.llama-cpp-cache}")"
ARCHIVE_PATH="${CACHE_ROOT}/llama.cpp-${COMMIT}.tar.gz"
DEFAULT_DEST="${CACHE_ROOT}/current-${TAG}-${COMMIT:0:12}"
DEST_DIR="$(abs_path "${DEST_ARG:-${DEFAULT_DEST}}")"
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

# Reuse an existing tree ONLY when it passes strict full-tree verification
# directly against the SHA-256-verified tarball (checking every directory,
# regular-file SHA-256 digest, and symlink target). Always return the resolved
# immutable directory path so consumers never race against future symlink flips.
if [[ "${FORCE_EXTRACT}" != "true" && -d "${DEST_DIR}" ]]; then
  RESOLVED_DIR="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "${DEST_DIR}")"
  if python3 "${VERIFY_TREE_SCRIPT}" \
      --archive "${ARCHIVE_PATH}" \
      --tree "${RESOLVED_DIR}" \
      --stamp "${STAMP_NAME}" >/dev/null 2>&1; then
    echo "${RESOLVED_DIR}"
    exit 0
  fi
fi

# Extract into a private temporary directory, write verification stamp, verify
# strictly against the tarball, and publish as an immutable release directory.
TMP_EXTRACT="$(mktemp -d "${RELEASES_DIR}/extract-${COMMIT}.XXXXXX")"
tar -xzf "${ARCHIVE_PATH}" -C "${TMP_EXTRACT}"

EXTRACTED_DIR="$(find "${TMP_EXTRACT}" -mindepth 1 -maxdepth 1 -type d | head -n1)"
if [[ -z "${EXTRACTED_DIR}" ]]; then
  echo "Error: extracted archive did not contain a top-level source directory" >&2
  exit 1
fi

printf '%s %s\n' "${COMMIT}" "${EXPECTED_SHA256}" > "${EXTRACTED_DIR}/${STAMP_NAME}"

python3 "${VERIFY_TREE_SCRIPT}" \
  --archive "${ARCHIVE_PATH}" \
  --tree "${EXTRACTED_DIR}" \
  --stamp "${STAMP_NAME}"

RELEASE_SUFFIX="$(basename "${TMP_EXTRACT}" | sed 's/^extract-//')"
IMMUTABLE_DIR="${RELEASES_DIR}/src-${TAG}-${RELEASE_SUFFIX}"
mv "${EXTRACTED_DIR}" "${IMMUTABLE_DIR}"

# Never move or remove a pre-existing non-symlink real directory out from under
# concurrent readers. If DEST_DIR is a legacy real directory, leave it untouched
# for existing readers and return the fresh immutable release directory directly
# (also updating a sidecar symlink atomically).
if [[ -e "${DEST_DIR}" && ! -L "${DEST_DIR}" ]]; then
  SIDECAR_LINK="${DEST_DIR}.current"
  TMP_LINK="$(mktemp -u "${DEST_PARENT}/.llama-link-${COMMIT}.XXXXXX")"
  ln -s "${IMMUTABLE_DIR}" "${TMP_LINK}"
  atomic_replace_symlink "${TMP_LINK}" "${SIDECAR_LINK}"
  TMP_LINK=""
  echo "${IMMUTABLE_DIR}"
  exit 0
fi

TMP_LINK="$(mktemp -u "${DEST_PARENT}/.llama-link-${COMMIT}.XXXXXX")"
ln -s "${IMMUTABLE_DIR}" "${TMP_LINK}"
atomic_replace_symlink "${TMP_LINK}" "${DEST_DIR}"
TMP_LINK=""

echo "${IMMUTABLE_DIR}"
