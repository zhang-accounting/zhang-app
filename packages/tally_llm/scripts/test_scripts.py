#!/usr/bin/env python3
"""Unit tests for build and entitlement helper scripts.

Covers:
1. check_ios_entitlement.py: missing key, boolean False, string "true",
   integer 1 (all MUST fail), and boolean True (MUST pass), both at root and
   under an `Entitlements` sub-dictionary.
2. fetch_llama_cpp.sh: offline SHA-256 verification, missing-file
   detection + automatic repair from verified archive, mutated-file detection,
   and concurrent reader preservation across atomic symlink switches.
"""

from __future__ import annotations

import hashlib
import os
import plistlib
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS_DIR))
import check_ios_entitlement as ent_checker  # noqa: E402


def write_plist(path: Path, payload: dict) -> None:
    with path.open("wb") as fp:
        plistlib.dump(payload, fp, fmt=plistlib.FMT_XML)


def test_m8_strict_boolean_entitlement() -> None:
    key = "com.apple.developer.kernel.increased-memory-limit"
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)

        # 1. Missing key -> FAIL
        p_missing = tmp / "missing.plist"
        write_plist(p_missing, {})
        ok, _ = ent_checker.check_bool_true(p_missing, key, None)
        assert not ok, "missing key must fail"

        # 2. Boolean False -> FAIL
        p_false = tmp / "false.plist"
        write_plist(p_false, {key: False})
        ok, _ = ent_checker.check_bool_true(p_false, key, None)
        assert not ok, "boolean False must fail"

        # 3. String "true" (the PlistBuddy bug!) -> FAIL
        p_str = tmp / "string_true.plist"
        write_plist(p_str, {key: "true"})
        ok, _ = ent_checker.check_bool_true(p_str, key, None)
        assert not ok, "string 'true' must fail"

        # 4. Integer 1 -> FAIL
        p_int = tmp / "int_one.plist"
        write_plist(p_int, {key: 1})
        ok, _ = ent_checker.check_bool_true(p_int, key, None)
        assert not ok, "integer 1 must fail"

        # 5. Boolean True -> PASS (both root and nested Entitlements dict)
        p_true = tmp / "true.plist"
        write_plist(p_true, {key: True})
        ok, _ = ent_checker.check_bool_true(p_true, key, None)
        assert ok, "boolean True must pass"

        p_profile_str = tmp / "profile_str.plist"
        write_plist(p_profile_str, {"Entitlements": {key: "true"}})
        ok, _ = ent_checker.check_bool_true(p_profile_str, key, "Entitlements")
        assert not ok, "profile string 'true' must fail"

        p_profile_true = tmp / "profile_true.plist"
        write_plist(p_profile_true, {"Entitlements": {key: True}})
        ok, _ = ent_checker.check_bool_true(p_profile_true, key, "Entitlements")
        assert ok, "profile boolean True must pass"

        # CLI exit code check
        rc_fail = ent_checker.main(["--plist", str(p_str), "--key", key])
        assert rc_fail == 1
        rc_ok = ent_checker.main(["--plist", str(p_true), "--key", key])
        assert rc_ok == 0

    print("PASS: strict boolean entitlement checks (all 7 cases)")


def test_m6_fetch_auto_repair_and_concurrent_reader() -> None:
    fetch_script = SCRIPTS_DIR / "fetch_llama_cpp.sh"
    commit = "5595b906da7fe0e9b60bdfa70ad657db6ca9e230"

    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        src_root = tmp / "sample_src" / f"llama.cpp-{commit}"
        files = {
            "CMakeLists.txt": "cmake_minimum_required(VERSION 3.22)\n",
            "include/llama.h": "// llama header v1\n",
            "src/llama.cpp": "// llama impl\n",
            "ggml/CMakeLists.txt": "# ggml\n",
            "ggml/include/ggml.h": "// ggml header\n",
        }
        for rel, content in files.items():
            f = src_root / rel
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text(content, encoding="utf-8")

        cache_dir = tmp / "cache"
        cache_dir.mkdir()
        archive_path = cache_dir / f"llama.cpp-{commit}.tar.gz"
        with tarfile.open(archive_path, "w:gz") as tf:
            tf.add(src_root, arcname=f"llama.cpp-{commit}")

        sha256 = hashlib.sha256(archive_path.read_bytes()).hexdigest()
        version_file = tmp / "llama_cpp_version.cmake"
        version_file.write_text(
            'set(TALLY_LLAMA_CPP_TAG "b13718")\n'
            f'set(TALLY_LLAMA_CPP_COMMIT "{commit}")\n'
            f'set(TALLY_LLAMA_CPP_TARBALL_SHA256 "{sha256}")\n',
            encoding="utf-8",
        )

        dest = tmp / "out" / "llama-src"
        env = os.environ.copy()
        env["TALLY_LLAMA_VERSION_FILE"] = str(version_file)
        env["TALLY_LLAMA_CACHE_DIR"] = str(cache_dir)

        def run_fetch(*extra_args: str) -> Path:
            proc = subprocess.run(
                ["bash", str(fetch_script), *extra_args, str(dest)],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            return Path(proc.stdout.strip())

        # 1. Initial verified extract creates symlink to immutable release dir.
        out1 = run_fetch()
        assert out1 == dest
        assert dest.is_symlink()
        release1 = dest.resolve()
        assert (dest / "include" / "llama.h").read_text() == "// llama header v1\n"

        # Keep an open reader handle inside release1 (simulating concurrent build).
        old_reader = (release1 / "src" / "llama.cpp").open("r", encoding="utf-8")
        try:
            # 2. Second call reuses verified tree without re-extracting.
            run_fetch()
            assert dest.resolve() == release1

            # 3. Delete include/llama.h to simulate a partial/corrupted tree;
            #    fetch_llama_cpp.sh MUST detect and auto-repair into a new
            #    immutable release via atomic symlink flip.
            (dest / "include" / "llama.h").unlink()
            assert not (dest / "include" / "llama.h").exists()

            run_fetch()
            release2 = dest.resolve()
            assert release2 != release1, "auto-repair must publish fresh immutable dir"
            assert (dest / "include" / "llama.h").read_text() == "// llama header v1\n"

            # Existing concurrent reader on release1 still works uninterrupted.
            assert old_reader.read() == "// llama impl\n"
            assert (release1 / "CMakeLists.txt").exists()

            # 4. Mutating a file is also caught by full-tree SHA-256 manifest.
            (dest / "src" / "llama.cpp").write_text("// corrupted\n", encoding="utf-8")
            run_fetch()
            release3 = dest.resolve()
            assert release3 != release2
            assert (dest / "src" / "llama.cpp").read_text() == "// llama impl\n"
        finally:
            old_reader.close()

    print("PASS: fetch_llama_cpp.sh auto-repair & concurrent reader tests")


if __name__ == "__main__":
    test_m8_strict_boolean_entitlement()
    test_m6_fetch_auto_repair_and_concurrent_reader()
