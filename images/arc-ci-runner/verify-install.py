#!/usr/bin/env python3
"""Fail the image build unless every locked tool has an executable install."""
import os
import subprocess
import sys
import tomllib
from pathlib import Path


def main(lock_path: str) -> int:
    tools = tomllib.loads(Path(lock_path).read_text())["tools"]
    failures = []
    for name, entries in sorted(tools.items()):
        for entry in entries if isinstance(entries, list) else [entries]:
            if not isinstance(entry, dict) or not entry.get("version"):
                continue
            version = entry["version"]
            result = subprocess.run(
                ["mise", "where", f"{name}@{version}"],
                check=False,
                capture_output=True,
                text=True,
            )
            install = Path(result.stdout.strip()) if result.returncode == 0 else None
            # mise backends do not all place the installed binary in ``bin``:
            # aqua and several GitHub-release plugins install it at the root
            # of the version directory. Walk the versioned install directory
            # so the image check verifies the actual installed payload for
            # both layouts.
            executables = (
                [p for p in install.rglob("*") if p.is_file() and os.access(p, os.X_OK)]
                if install and install.is_dir()
                else []
            )
            if not install or not install.is_dir() or install.name != version or not executables:
                failures.append(f"{name}@{version}")
                continue
            print(f"LOCKED_EXECUTABLE=PASS {name}@{version}")
    if failures:
        print("LOCKED_EXECUTABLE=FAIL " + ", ".join(failures), file=sys.stderr)
        return 1
    print(f"LOCKED_EXECUTABLES=PASS count={sum(len(v) if isinstance(v, list) else 1 for v in tools.values())}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1]))
