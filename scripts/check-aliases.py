#!/usr/bin/env python3
"""Check subpackage alias files against the root weave package.

Stdlib only. Fails on alias rows that are not `Name :: w.Target`, targets
missing from the root package, duplicate alias names, and missing FS
reader/writer aliases in files/. Prints the direct row count per package.
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ROW = re.compile(r"^([A-Za-z_]\w*)\s*::\s*w\.([A-Za-z_]\w*)$")
FS_ALIASES = {
    "read_at", "write_at", "read_full_at", "read_file", "write_file",
    "read_ranges_at", "write_ranges_at", "handle_read", "handle_write",
    "async_read_at", "async_write_at",
}


def root_symbols():
    names = set()
    for path in ROOT.glob("*.odin"):
        if path.name.endswith("_test.odin"):
            continue
        text = path.read_text(encoding="utf-8")
        names.update(re.findall(r"^[ \t]*([A-Za-z_]\w*)[ \t]*::", text, re.M))
        names.update(re.findall(r"^([A-Za-z_]\w*)[ \t]*(?::=|:[^:=])", text, re.M))
    return names


def check_package(path, symbols, errors):
    rows, seen = [], {}
    for lineno, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("//") or line.startswith("package ") or line == 'import w ".."':
            continue
        match = ROW.match(line)
        if not match:
            errors.append(f"{path}:{lineno}: not a direct alias row: {line}")
            continue
        alias, target = match.groups()
        if alias in seen:
            errors.append(f"{path}:{lineno}: duplicate alias {alias} (first at line {seen[alias]})")
        seen[alias] = lineno
        if target not in symbols:
            errors.append(f"{path}:{lineno}: root has no symbol {target}")
        rows.append(alias)
    return rows


def main():
    symbols, errors = root_symbols(), []
    packages = sorted(ROOT.glob("*/aliases.odin"))
    if not packages:
        errors.append(f"{ROOT}: no subpackage alias files found")
    for path in packages:
        rows = check_package(path, symbols, errors)
        print(f"{path.parent.name}: {len(rows)} alias rows")
        if path.parent.name == "files":
            errors += [f"{path}: missing FS alias {name}" for name in sorted(FS_ALIASES - set(rows))]
    for error in errors:
        print(error, file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
