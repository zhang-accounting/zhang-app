#!/usr/bin/env python3
"""Archive-derived full-tree integrity verifier for pinned llama.cpp sources.

Derives the trusted set of expected directories, regular files (with SHA-256),
and symlinks (with exact link targets) directly from the SHA-256-verified
`.tar.gz` archive, and strictly verifies that the extracted directory matches
it with zero missing entries, zero extra entries, zero content mutations, and
zero symlink modifications.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import sys
import tarfile
from pathlib import Path

CORE_REQUIRED_FILES = (
    "CMakeLists.txt",
    "include/llama.h",
    "src/llama.cpp",
    "ggml/CMakeLists.txt",
    "ggml/include/ggml.h",
)


def _sha256_stream(fp) -> str:
    h = hashlib.sha256()
    while True:
        chunk = fp.read(65536)
        if not chunk:
            break
        h.update(chunk)
    return h.hexdigest()


def _sha256_file(path: Path) -> str:
    with path.open("rb") as fp:
        return _sha256_stream(fp)


def _add_parent_dirs(rel_path: str, expected_dirs: set[str]) -> None:
    parent = os.path.dirname(rel_path)
    while parent and parent != ".":
        expected_dirs.add(parent)
        parent = os.path.dirname(parent)


def build_archive_expectation(
    archive_path: Path,
) -> tuple[set[str], dict[str, str], dict[str, str]]:
    expected_dirs: set[str] = set()
    expected_files: dict[str, str] = {}
    expected_links: dict[str, str] = {}
    root_prefix: str | None = None

    with tarfile.open(archive_path, "r:gz") as tf:
        for member in tf.getmembers():
            raw_name = member.name.lstrip("./")
            if not raw_name or raw_name == ".":
                continue
            parts = raw_name.split("/")
            if root_prefix is None:
                root_prefix = parts[0]
            elif parts[0] != root_prefix:
                raise ValueError(
                    f"archive has multiple top-level entries: {root_prefix!r} vs {parts[0]!r}"
                )
            if len(parts) == 1:
                continue
            rel = "/".join(parts[1:]).rstrip("/")
            if not rel:
                continue
            if member.isdir():
                expected_dirs.add(rel)
                _add_parent_dirs(rel, expected_dirs)
            elif member.issym():
                expected_links[rel] = member.linkname
                _add_parent_dirs(rel, expected_dirs)
            elif member.isfile():
                extracted = tf.extractfile(member)
                if extracted is None:
                    raise ValueError(f"failed to read archive member {member.name!r}")
                expected_files[rel] = _sha256_stream(extracted)
                _add_parent_dirs(rel, expected_dirs)
            else:
                raise ValueError(
                    f"unsupported tar member type for {member.name!r}: {member.type!r}"
                )

    for required in CORE_REQUIRED_FILES:
        if required not in expected_files:
            raise ValueError(f"archive missing required core file {required!r}")

    return expected_dirs, expected_files, expected_links


def verify_tree_against_archive(
    archive_path: Path,
    tree_path: Path,
    stamp_name: str,
) -> tuple[bool, str]:
    if not tree_path.is_dir():
        return False, f"tree path does not exist or is not a directory: {tree_path}"

    stamp_file = tree_path / stamp_name
    if not stamp_file.is_file() or stamp_file.is_symlink():
        return False, f"missing verification stamp {stamp_name!r}"

    try:
        expected_dirs, expected_files, expected_links = build_archive_expectation(
            archive_path
        )
    except Exception as exc:
        return False, f"failed to inspect archive {archive_path}: {exc}"

    actual_dirs: set[str] = set()
    actual_files: dict[str, Path] = {}
    actual_links: dict[str, str] = {}

    root_str = str(tree_path.resolve())
    for cur_dir, dirnames, filenames in os.walk(root_str, followlinks=False):
        rel_dir = os.path.relpath(cur_dir, root_str)
        if rel_dir != ".":
            rel_dir_posix = rel_dir.replace(os.sep, "/")
            actual_dirs.add(rel_dir_posix)

        # os.walk places symlinks to directories in dirnames; classify them as
        # links and prevent descent.
        kept_dirs: list[str] = []
        for dname in dirnames:
            full = os.path.join(cur_dir, dname)
            rel = os.path.relpath(full, root_str).replace(os.sep, "/")
            if os.path.islink(full):
                actual_links[rel] = os.readlink(full)
            else:
                kept_dirs.append(dname)
        dirnames[:] = kept_dirs

        for fname in filenames:
            full = os.path.join(cur_dir, fname)
            rel = os.path.relpath(full, root_str).replace(os.sep, "/")
            if rel == stamp_name:
                continue
            if os.path.islink(full):
                actual_links[rel] = os.readlink(full)
            elif os.path.isfile(full):
                actual_files[rel] = Path(full)
            else:
                return False, f"unexpected special entry in tree: {rel!r}"

    if actual_dirs != expected_dirs:
        missing = sorted(expected_dirs - actual_dirs)[:5]
        extra = sorted(actual_dirs - expected_dirs)[:5]
        return False, f"directory mismatch: missing={missing}, extra={extra}"

    if actual_links != expected_links:
        missing = sorted(set(expected_links) - set(actual_links))[:5]
        extra = sorted(set(actual_links) - set(expected_links))[:5]
        changed = [
            k
            for k in expected_links
            if k in actual_links and actual_links[k] != expected_links[k]
        ][:5]
        return (
            False,
            f"symlink mismatch: missing={missing}, extra={extra}, changed={changed}",
        )

    expected_file_keys = set(expected_files.keys())
    actual_file_keys = set(actual_files.keys())
    if actual_file_keys != expected_file_keys:
        missing = sorted(expected_file_keys - actual_file_keys)[:5]
        extra = sorted(actual_file_keys - expected_file_keys)[:5]
        return False, f"file set mismatch: missing={missing}, extra={extra}"

    for rel, expected_digest in expected_files.items():
        actual_digest = _sha256_file(actual_files[rel])
        if actual_digest != expected_digest:
            return False, f"SHA-256 mismatch on {rel!r}"

    return True, f"verified {len(expected_files)} files and {len(expected_links)} symlinks"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Verify extracted llama.cpp tree strictly against its verified tarball"
    )
    parser.add_argument("--archive", required=True, help="Path to SHA-256-verified .tar.gz")
    parser.add_argument("--tree", required=True, help="Path to extracted source directory")
    parser.add_argument("--stamp", required=True, help="Verification stamp filename at tree root")
    args = parser.parse_args(argv)

    ok, detail = verify_tree_against_archive(
        Path(args.archive),
        Path(args.tree),
        args.stamp,
    )
    if ok:
        return 0
    print(f"Tree verification failed: {detail}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
