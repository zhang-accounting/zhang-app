#!/usr/bin/env python3
"""Unit tests for build and entitlement helper scripts.

Covers:
1. check_ios_entitlement.py: missing key, boolean False, string "true",
   integer 1 (all MUST fail), and boolean True (MUST pass), both at root and
   under an `Entitlements` sub-dictionary.
2. fetch_llama_cpp.sh + verify_llama_tree.py:
   - Offline SHA-256 verification and relative path normalization;
   - Missing non-core file detection & automatic repair;
   - Extra injected file detection & automatic repair;
   - Symlink target mutation and regular-file-to-symlink replacement detection;
   - Legacy real-directory migration with concurrent repeated path `open()`
     (zero disappearance window / zero FileNotFoundError);
   - Steady-state atomic symlink switching with concurrent repeated path `open()`.
"""

from __future__ import annotations

import hashlib
import os
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPTS_DIR))
import check_ios_entitlement as ent_checker  # noqa: E402


def write_plist(path: Path, payload: dict) -> None:
    with path.open("wb") as fp:
        plistlib.dump(payload, fp, fmt=plistlib.FMT_XML)


def test_strict_boolean_entitlement() -> None:
    key = "com.apple.developer.kernel.increased-memory-limit"
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td).resolve()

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

        # 3. String "true" -> FAIL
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

        rc_fail = ent_checker.main(["--plist", str(p_str), "--key", key])
        assert rc_fail == 1
        rc_ok = ent_checker.main(["--plist", str(p_true), "--key", key])
        assert rc_ok == 0

    print("PASS: strict boolean entitlement checks (all 7 cases)")


def test_fetch_archive_verification_and_zero_gap_publication() -> None:
    fetch_script = SCRIPTS_DIR / "fetch_llama_cpp.sh"
    commit = "5595b906da7fe0e9b60bdfa70ad657db6ca9e230"

    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td).resolve()
        src_root = tmp / "sample_src" / f"llama.cpp-{commit}"
        files = {
            "CMakeLists.txt": "cmake_minimum_required(VERSION 3.22)\n",
            "include/llama.h": "// llama header v1\n",
            "src/llama.cpp": "// llama impl\n",
            "src/non_core_helper.cpp": "// non-core helper\n",
            "ggml/CMakeLists.txt": "# ggml\n",
            "ggml/include/ggml.h": "// ggml header\n",
        }
        for rel, content in files.items():
            f = src_root / rel
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text(content, encoding="utf-8")
        # Include an archive symlink to test symlink target verification.
        os.symlink("llama.h", src_root / "include" / "llama_alias.h")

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

        env = os.environ.copy()
        env["TALLY_LLAMA_VERSION_FILE"] = str(version_file)
        env["TALLY_LLAMA_CACHE_DIR"] = str(cache_dir)

        def run_fetch(dest_arg: str, *extra_args: str, cwd: Path | None = None) -> Path:
            proc = subprocess.run(
                ["bash", str(fetch_script), *extra_args, dest_arg],
                env=env,
                cwd=str(cwd) if cwd else None,
                capture_output=True,
                text=True,
                check=True,
            )
            return Path(proc.stdout.strip())

        # 1. Relative path normalization & initial verified extract returns
        #    the absolute immutable release directory while updating the link.
        rel_dest = tmp / "rel_out" / "llama-src"
        release1 = run_fetch("rel_out/llama-src", cwd=tmp)
        assert rel_dest.is_symlink()
        assert release1 == rel_dest.resolve()
        assert release1.is_dir() and not release1.is_symlink()
        assert (release1 / "src" / "non_core_helper.cpp").read_text() == "// non-core helper\n"
        assert os.readlink(release1 / "include" / "llama_alias.h") == "llama.h"

        # 2. Second call reuses the exact verified immutable release.
        reused = run_fetch(str(rel_dest))
        assert reused == release1

        # 3. Missing NON-CORE file must trigger automatic repair into a fresh
        #    immutable release directory.
        (release1 / "src" / "non_core_helper.cpp").unlink()
        release2 = run_fetch(str(rel_dest))
        assert release2 != release1
        assert rel_dest.resolve() == release2
        assert (release2 / "src" / "non_core_helper.cpp").read_text() == "// non-core helper\n"

        # 4. Extra injected file must trigger automatic repair.
        (release2 / "extra_untracked.txt").write_text("rogue", encoding="utf-8")
        release3 = run_fetch(str(rel_dest))
        assert release3 != release2
        assert not (release3 / "extra_untracked.txt").exists()

        # 5. Mutated symlink target must trigger automatic repair.
        (release3 / "include" / "llama_alias.h").unlink()
        os.symlink("wrong_target.h", release3 / "include" / "llama_alias.h")
        release4 = run_fetch(str(rel_dest))
        assert release4 != release3
        assert os.readlink(release4 / "include" / "llama_alias.h") == "llama.h"

        # 6. Regular file replaced with symlink must trigger automatic repair.
        (release4 / "src" / "llama.cpp").unlink()
        os.symlink("non_core_helper.cpp", release4 / "src" / "llama.cpp")
        release5 = run_fetch(str(rel_dest))
        assert release5 != release4
        assert not (release5 / "src" / "llama.cpp").is_symlink()
        assert (release5 / "src" / "llama.cpp").read_text() == "// llama impl\n"

        # 7. Concurrent reader repeatedly opening files by path from the
        #    returned immutable release while --force-extract publishes newer
        #    releases -> ZERO errors (even on APFS).
        stop_event = threading.Event()
        reader_errors: list[str] = []
        reads_completed = 0

        def continuous_path_reader(target_path: Path) -> None:
            nonlocal reads_completed
            file_to_open = target_path / "src" / "llama.cpp"
            while not stop_event.is_set():
                try:
                    with file_to_open.open("r", encoding="utf-8") as fp:
                        data = fp.read()
                    if data != "// llama impl\n":
                        reader_errors.append(f"unexpected content: {data!r}")
                    reads_completed += 1
                except Exception as exc:
                    reader_errors.append(f"{type(exc).__name__}: {exc}")

        t_imm = threading.Thread(target=continuous_path_reader, args=(release5,))
        t_imm.start()
        try:
            for _ in range(3):
                newer = run_fetch(str(rel_dest), "--force-extract")
                assert newer != release5
                assert (newer / "src" / "llama.cpp").read_text() == "// llama impl\n"
        finally:
            stop_event.set()
            t_imm.join()
        assert not reader_errors, f"immutable release reader errors: {reader_errors[:5]}"
        assert reads_completed > 0

        # 8. Legacy real directory (pre-symlink upgrade) with concurrent
        #    repeated path `open()` -> legacy dir is NEVER moved/deleted, zero
        #    reader failures, and returned path is a fresh verified immutable dir.
        legacy_dir = tmp / "legacy_real_dir"
        (legacy_dir / "src").mkdir(parents=True)
        (legacy_dir / "src" / "llama.cpp").write_text("// llama impl\n", encoding="utf-8")

        stop_event.clear()
        reader_errors.clear()
        reads_completed = 0
        t_leg = threading.Thread(target=continuous_path_reader, args=(legacy_dir,))
        t_leg.start()
        try:
            migrated_out = run_fetch(str(legacy_dir))
        finally:
            stop_event.set()
            t_leg.join()

        assert not reader_errors, f"legacy migration reader errors: {reader_errors[:5]}"
        assert reads_completed > 0
        assert legacy_dir.is_dir() and not legacy_dir.is_symlink()
        assert migrated_out != legacy_dir
        assert migrated_out.is_dir()
        assert (migrated_out / "include" / "llama.h").read_text() == "// llama header v1\n"
        assert (migrated_out / "src" / "non_core_helper.cpp").read_text() == "// non-core helper\n"

    print("PASS: fetch_llama_cpp.sh archive-derived verification & zero-gap publication tests")


def test_android_copy_helper_java() -> None:
    javac = shutil.which("javac")
    java = shutil.which("java")
    has_jdk = False
    if javac and java:
        probe = subprocess.run(
            [javac, "-version"],
            capture_output=True,
            text=True,
        )
        has_jdk = probe.returncode == 0
    if not has_jdk:
        if os.environ.get("CI") == "true":
            raise AssertionError(
                "Working javac/java JDK must be available in CI to run TallyFileCopyHelperTest"
            )
        print("SKIP: JDK unavailable locally; skipping TallyFileCopyHelperTest")
        return

    pkg_root = SCRIPTS_DIR.parent
    java_main_dir = (
        pkg_root
        / "android"
        / "src"
        / "main"
        / "java"
        / "com"
        / "zhangaccounting"
        / "tally_llm"
    )
    copy_helper_src = java_main_dir / "TallyFileCopyHelper.java"
    ocr_helper_src = java_main_dir / "TallyOcrHelper.java"
    copy_test_src = pkg_root / "android" / "test_java" / "TallyFileCopyHelperTest.java"
    ocr_test_src = pkg_root / "android" / "test_java" / "TallyOcrHelperTest.java"
    for path in (copy_helper_src, ocr_helper_src, copy_test_src, ocr_test_src):
        assert path.is_file(), f"Missing {path}"

    with tempfile.TemporaryDirectory() as td:
        subprocess.run(
            [
                javac,
                "-d",
                td,
                str(copy_helper_src),
                str(ocr_helper_src),
                str(copy_test_src),
                str(ocr_test_src),
            ],
            check=True,
        )
        for main_cls in (
            "com.zhangaccounting.tally_llm.TallyFileCopyHelperTest",
            "com.zhangaccounting.tally_llm.TallyOcrHelperTest",
        ):
            proc = subprocess.run(
                [java, "-cp", td, main_cls],
                check=True,
                capture_output=True,
                text=True,
            )
            print(proc.stdout.strip())


if __name__ == "__main__":
    test_strict_boolean_entitlement()
    test_fetch_archive_verification_and_zero_gap_publication()
    test_android_copy_helper_java()
