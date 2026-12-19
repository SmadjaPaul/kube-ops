#!/usr/bin/env python3
"""PLT-941: every .justfile recipe has a mise task with the same name and the same commands.

The gate compares the command text of the two surfaces (comments, the leading `@` of just and the
argument plumbing aside). It runs while both surfaces exist; the recipes kept in just on purpose
(Doppler operator path, awaiting the owner's agreement) are the only ones without a task.
Run with `python3 -I tests/mise-just-equivalence.py` (needs just and mise on PATH, or ./bin/mise).
"""

import json
import os
import re
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
JUST_ONLY = {
    # Free-form arguments and flags: mise reads `:::` and options itself, just passes them through.
    "app-test",
    "verify-delivery",
    "oke-bootstrap",
    "post-merge-verify",
}
JUST_PRIVATE = {"default"}


def run(args):
    return subprocess.run(args, cwd=ROOT, check=True, capture_output=True, text=True).stdout


def normalize(line):
    line = line.strip().lstrip("@").strip()
    # Quoted and unquoted forms stay distinct: dropping the quotes (word splitting, globbing) must fail.
    line = re.sub(r'"\$\{usage_\w+\}"|"\$1"', '"ARG"', line)
    line = re.sub(r"\$\{usage_\w+\}|\$1\b", "ARG", line)
    line = line.replace(' "$@"', "")
    line = line.replace("just check", "mise run check")
    return re.sub(r"\s+", " ", line)


def just_commands(recipe):
    out = []
    for fragments in recipe["body"]:
        text = "".join(f if isinstance(f, str) else "ARG" for f in fragments)
        if text.strip() and not text.strip().startswith("#"):
            out.append(normalize(text))
    return out


def mise_commands(task):
    out = []
    for entry in task["run"]:
        for line in entry.split("\n"):
            if line.strip() and not line.strip().startswith("#"):
                out.append(normalize(line))
    return out


SHELL = "bash -euo pipefail -c"  # `set shell` of the justfile: tasks must run in the same shell.


def just_parameters(recipe):
    return [(p["name"].lower(), p.get("default")) for p in recipe.get("parameters", [])]


def mise_parameters(task):
    out = []
    for match in re.finditer(r'arg "[<\[]([\w-]+)[>\]]"(?: default="([^"]*)")?', task.get("usage") or ""):
        out.append((match.group(1).replace("-", "_"), match.group(2)))
    return out


def main():
    just = shutil.which("just")
    # The pinned bootstrap first: argument handling depends on the mise version.
    mise = os.path.join(ROOT, "bin", "mise")
    if not os.access(mise, os.X_OK):
        mise = shutil.which("mise")
    if not just:
        print("MISE_JUST_EQUIVALENCE=SKIPPED (just absent)")
        return 0
    recipes = json.loads(run([just, "--justfile", ".justfile", "--dump", "--dump-format", "json"]))["recipes"]
    tasks = {t["name"]: t for t in json.loads(run([mise, "tasks", "ls", "--json"]))}
    errors = []
    with open(os.path.join(ROOT, "bin", "mise"), encoding="utf-8") as handle:
        bootstrap = handle.read()
    if "cache_home" in bootstrap:
        errors.append("bin/mise: no fallback to a cached binary without checksum (PLT-941, factory-review)")
    for guard in ("must be an absolute path", "refusing to run", "does not report the pinned version"):
        if guard not in bootstrap:
            errors.append(f"bin/mise: guard missing before exec: {guard}")
    for name, recipe in sorted(recipes.items()):
        if name in JUST_PRIVATE:
            continue
        if name in JUST_ONLY:
            if name in tasks:
                errors.append(f"{name}: kept in just on purpose, it must not have a task yet")
            continue
        task = tasks.get(name)
        if task is None:
            errors.append(f"{name}: no mise task with the same name")
            continue
        if task.get("shell") != SHELL:
            errors.append(f"{name}: the task must run in `{SHELL}` like the justfile")
        named = [p for p in recipe.get("parameters", []) if p["kind"] == "singular"]
        if [(p["name"].lower(), p.get("default")) for p in named] != mise_parameters(task):
            errors.append(f"{name}: arguments (names, order, defaults) differ between the justfile and the mise task")
        if just_commands(recipe) != mise_commands(task):
            errors.append(f"{name}: commands differ between the justfile and the mise task")
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(f"MISE_JUST_EQUIVALENCE=PASS ({len(recipes) - len(JUST_PRIVATE) - len(JUST_ONLY)} recipes compared)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
