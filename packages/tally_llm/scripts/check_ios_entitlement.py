#!/usr/bin/env python3
"""Strict typed plistlib checker/editor for iOS entitlements.

Unlike `/usr/libexec/PlistBuddy`, which prints both boolean `<true/>` and
string `<string>true</string>` as `"true"`, this script parses XML/binary
plists with Python's `plistlib` and requires `type(value) is bool and value is
True` (rejecting missing keys, `False`, `"true"`, and `1`).
"""

from __future__ import annotations

import argparse
import plistlib
import sys
from pathlib import Path


def check_bool_true(plist_path: Path, key: str, subdict: str | None) -> tuple[bool, str]:
    try:
        with plist_path.open("rb") as fp:
            data = plistlib.load(fp)
    except Exception as exc:
        return False, f"failed to parse plist {plist_path}: {exc}"

    if not isinstance(data, dict):
        return False, f"plist root is {type(data).__name__}, expected dict"

    target = data
    if subdict:
        if subdict not in data or not isinstance(data[subdict], dict):
            return False, f"subdict {subdict!r} missing or not a dict"
        target = data[subdict]

    if key not in target:
        return False, f"key {key!r} is missing"

    val = target[key]
    if type(val) is bool and val is True:
        return True, f"{key}=bool(True)"

    return False, f"key {key!r} must be boolean True, got {type(val).__name__}({val!r})"


def remove_key(plist_path: Path, key: str, subdict: str | None) -> None:
    with plist_path.open("rb") as fp:
        data = plistlib.load(fp)
    target = data[subdict] if subdict else data
    if isinstance(target, dict) and key in target:
        del target[key]
        with plist_path.open("wb") as fp:
            plistlib.dump(data, fp, fmt=plistlib.FMT_XML)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Validate strict boolean True iOS entitlement")
    parser.add_argument("--plist", required=True, help="Path to .entitlements or .plist file")
    parser.add_argument("--key", required=True, help="Entitlement key name")
    parser.add_argument("--dict", dest="subdict", default=None, help="Optional top-level dict (e.g. Entitlements)")
    parser.add_argument("--remove-key", action="store_true", help="Remove --key from --plist instead of checking")
    args = parser.parse_args(argv)

    plist_path = Path(args.plist)
    if args.remove_key:
        remove_key(plist_path, args.key, args.subdict)
        return 0

    ok, detail = check_bool_true(plist_path, args.key, args.subdict)
    if ok:
        print(f"OK: {plist_path}: {detail}")
        return 0
    print(f"FAIL: {plist_path}: {detail}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
