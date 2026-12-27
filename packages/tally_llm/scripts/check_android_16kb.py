#!/usr/bin/env python3
"""Verify Android 16 KB ELF alignment and GNU_RELRO tail-page safety across all
packaged 64-bit ABIs in APK and AAB artifacts.

Checks:
1. `libtally_llm.so` is packaged strictly for `arm64-v8a` in both APK and AAB.
2. Every 64-bit ABI directory present in APK (`lib/<abi>`) and AAB
   (`base/lib/<abi>`) — e.g. `arm64-v8a`, `x86_64`, `riscv64` — is inspected.
3. For every `*.so` in every 64-bit ABI:
   - At least one `LOAD` program header exists;
   - Every `LOAD` segment has `Align >= 0x4000` (16 KB);
   - If a `GNU_RELRO` segment falls inside a writable (`W`) `LOAD` segment and
     non-RELRO writable data exists beyond `relro_end` in that same `LOAD`
     segment (`load_end > relro_end`), then `relro_end` must be 16 KB page
     aligned (`relro_end % 0x4000 == 0`) so `mprotect(PROT_READ)` on a 16 KB
     device cannot make non-RELRO writable data read-only.
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable

PAGE_SIZE_16KB = 0x4000
ANDROID_64BIT_ABIS = frozenset({"arm64-v8a", "x86_64", "riscv64"})

_HEX_RE = re.compile(r"^0x[0-9a-fA-F]+$")
_FLAG_TOKEN_RE = re.compile(r"^[RWE]+$")
_TARGET_SEGMENT_TYPES = frozenset({"LOAD", "GNU_RELRO"})


@dataclass(frozen=True)
class ProgramHeader:
    seg_type: str
    offset: int
    vaddr: int
    paddr: int
    filesz: int
    memsz: int
    flags: str
    align: int

    @property
    def vend(self) -> int:
        return self.vaddr + self.memsz


def parse_readelf_program_headers(output: str) -> tuple[list[ProgramHeader], list[str]]:
    """Parses `readelf -lW` output into `(headers, parse_errors)`.

    Recognizes target `LOAD` and `GNU_RELRO` rows first, supports empty flags
    (7 columns when none of R/W/E are set), single-token flags (8 columns such
    as `R`/`RW`/`RWE`), and multi-token flags (9+ columns such as `R E`), and
    fails closed by recording an error for ANY malformed `LOAD` or `GNU_RELRO`
    row instead of silently skipping it.
    """
    headers: list[ProgramHeader] = []
    errors: list[str] = []
    for line_no, raw_line in enumerate(output.splitlines(), start=1):
        line = raw_line.strip()
        if not line:
            continue
        tokens = line.split()
        seg_type = tokens[0]
        if seg_type not in _TARGET_SEGMENT_TYPES:
            continue

        # Valid formats:
        #   7 cols (empty flags): Type Off VirtAddr PhysAddr FileSiz MemSiz Align
        #   8 cols (1 flag tok):  Type Off VirtAddr PhysAddr FileSiz MemSiz Flg Align
        #   9+ cols (spaced flg): Type Off VirtAddr PhysAddr FileSiz MemSiz R E Align
        if len(tokens) < 7 or len(tokens) > 10:
            errors.append(
                f"line {line_no}: malformed {seg_type} program header ({len(tokens)} columns): {line}"
            )
            continue

        if not all(_HEX_RE.match(tok) for tok in tokens[1:6]) or not _HEX_RE.match(tokens[-1]):
            errors.append(
                f"line {line_no}: non-hex numeric field in {seg_type} program header: {line}"
            )
            continue

        flag_tokens = tokens[6:-1]
        if any(not _FLAG_TOKEN_RE.match(tok) for tok in flag_tokens):
            errors.append(
                f"line {line_no}: invalid flags in {seg_type} program header: {line}"
            )
            continue
        joined_flags = "".join(flag_tokens)
        if len(set(joined_flags)) != len(joined_flags):
            errors.append(
                f"line {line_no}: duplicate flag bits in {seg_type} program header: {line}"
            )
            continue

        headers.append(
            ProgramHeader(
                seg_type=seg_type,
                offset=int(tokens[1], 16),
                vaddr=int(tokens[2], 16),
                paddr=int(tokens[3], 16),
                filesz=int(tokens[4], 16),
                memsz=int(tokens[5], 16),
                flags=" ".join(flag_tokens),
                align=int(tokens[-1], 16),
            )
        )
    return headers, errors


def check_program_headers_16kb(
    so_name: str, readelf_output: str
) -> tuple[bool, list[str]]:
    """Returns `(ok, messages)` validating 16 KB LOAD align & GNU_RELRO tail safety."""
    headers, parse_errors = parse_readelf_program_headers(readelf_output)
    loads = [h for h in headers if h.seg_type == "LOAD"]
    relros = [h for h in headers if h.seg_type == "GNU_RELRO"]

    messages: list[str] = []
    ok = True
    for err in parse_errors:
        ok = False
        messages.append(f"::error::{so_name}: {err}")

    if not loads:
        messages.append(f"::error::{so_name}: no ELF LOAD segments found")
        return False, messages
    for load in loads:
        messages.append(
            f"  {so_name}: LOAD vaddr={hex(load.vaddr)}..{hex(load.vend)} "
            f"flg='{load.flags}' align={hex(load.align)}"
        )
        if load.align < PAGE_SIZE_16KB:
            ok = False
            messages.append(
                f"::error::{so_name}: ELF LOAD alignment {hex(load.align)} < 0x4000 (16 KB)"
            )

    writable_loads = [l for l in loads if "W" in l.flags]
    for relro in relros:
        messages.append(
            f"  {so_name}: GNU_RELRO vaddr={hex(relro.vaddr)}..{hex(relro.vend)}"
        )
        for wload in writable_loads:
            # Check if GNU_RELRO overlaps this writable LOAD segment.
            if relro.vaddr < wload.vend and relro.vend > wload.vaddr:
                # If writable non-RELRO data follows relro.vend inside the same
                # writable LOAD segment, relro.vend MUST fall on a 16 KB page
                # boundary so mprotect(PROT_READ) does not protect writable data.
                if wload.vend > relro.vend and (relro.vend % PAGE_SIZE_16KB) != 0:
                    ok = False
                    messages.append(
                        f"::error::{so_name}: GNU_RELRO end {hex(relro.vend)} is not "
                        f"16 KB aligned while writable LOAD extends to {hex(wload.vend)} "
                        f"(tail page shares RELRO and writable data)"
                    )

    return ok, messages


def discover_packaged_64bit_so_files(lib_root: Path) -> list[tuple[str, Path]]:
    """Finds all `*.so` files inside every packaged 64-bit ABI under `lib_root`."""
    results: list[tuple[str, Path]] = []
    if not lib_root.is_dir():
        return results
    for abi_dir in sorted(lib_root.iterdir()):
        if not abi_dir.is_dir():
            continue
        abi = abi_dir.name
        if abi not in ANDROID_64BIT_ABIS:
            continue
        for so_file in sorted(abi_dir.glob("*.so")):
            if so_file.is_file():
                results.append((abi, so_file))
    return results


def verify_directory_tree(
    label: str,
    lib_root: Path,
    expected_tally_abis: Iterable[str] = ("arm64-v8a",),
) -> bool:
    expected = set(expected_tally_abis)
    found_tally_abis: set[str] = set()
    if lib_root.is_dir():
        for abi_dir in lib_root.iterdir():
            if abi_dir.is_dir() and (abi_dir / "libtally_llm.so").is_file():
                found_tally_abis.add(abi_dir.name)
    print(f"{label} libtally_llm.so ABIs: {sorted(found_tally_abis)}")
    if found_tally_abis != expected:
        print(
            f"::error::{label}: expected libtally_llm.so ABIs {sorted(expected)}, "
            f"got {sorted(found_tally_abis)}"
        )
        return False

    so_files = discover_packaged_64bit_so_files(lib_root)
    if not so_files:
        print(f"::error::{label}: no 64-bit native .so libraries found under {lib_root}")
        return False

    packaged_64_abis = sorted({abi for abi, _ in so_files})
    print(f"{label} packaged 64-bit ABIs checked: {packaged_64_abis} ({len(so_files)} .so files)")

    all_ok = True
    for abi, so_path in so_files:
        proc = subprocess.run(
            ["readelf", "-lW", str(so_path)],
            capture_output=True,
            text=True,
            check=True,
        )
        ok, msgs = check_program_headers_16kb(f"{label}/{abi}/{so_path.name}", proc.stdout)
        for msg in msgs:
            print(msg)
        if not ok:
            all_ok = False
    return all_ok


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Verify 16 KB ELF LOAD alignment and GNU_RELRO tail safety across 64-bit ABIs."
    )
    parser.add_argument("--apk-lib-dir", type=Path, required=True)
    parser.add_argument("--aab-lib-dir", type=Path, required=True)
    args = parser.parse_args(argv)

    apk_ok = verify_directory_tree("APK", args.apk_lib_dir)
    aab_ok = verify_directory_tree("AAB", args.aab_lib_dir)
    return 0 if (apk_ok and aab_ok) else 1


if __name__ == "__main__":
    sys.exit(main())
