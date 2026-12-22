#!/usr/bin/env bash
# PLT-1064 : tout chemin du depot deploye par Argo CD est rendu par scripts/check-sensitive-objects.sh. Un chemin est
# couvert s'il est une racine jugee, ou s'il est atteint par les `resources`, `components` et `bases` d'une racine.
# Sources : Application et ApplicationSet ecrits dans k8s/ (path, directories, files). Sans cluster ni reseau.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
fail() { echo "SENSITIVE_ROOTS_TEST=FAIL $*" >&2; exit 1; }
tmp="$(mktemp -d "${TMPDIR:-/tmp}/sensitive-roots.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/roots.py" <<'PY'
import glob, os, re, sys
import yaml

roots, deployed, reached = set(sys.argv[1:]), {}, set()
Loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def load(path):
    with open(path, encoding="utf-8") as fh:
        return [d for d in yaml.load_all(fh, Loader) if isinstance(d, dict)]


def generators(items):
    for g in items or []:
        yield g
        for nested in ("matrix", "merge"):
            yield from generators((g.get(nested) or {}).get("generators"))


def add(path, origin):
    if "{{" in path:
        # Un gabarit d'apercu vise une application : chaque dossier possible compte.
        path = re.sub(r"\{\{.*\}\}", "*", path, flags=re.S)
    for hit in glob.glob(path.strip()):
        deployed.setdefault(os.path.normpath(hit if os.path.isdir(hit) else os.path.dirname(hit)), origin)


for base, dirs, files in os.walk("k8s"):
    dirs[:] = [d for d in dirs if d != "charts"]
    for name in files:
        path = os.path.join(base, name)
        if not name.endswith((".yaml", ".yml")):
            continue
        with open(path, encoding="utf-8") as fh:
            if not re.search(r"^kind: *[\"']?Application(Set)?\b", fh.read(), re.M):
                continue
        for doc in load(path):
            if doc.get("kind") not in ("Application", "ApplicationSet"):
                continue
            spec = doc.get("spec") or {}
            for g in generators(spec.get("generators")):
                git = g.get("git") or {}
                if "kube-ops" in str(git.get("repoURL")):
                    for item in (git.get("directories") or []) + (git.get("files") or []):
                        if not item.get("exclude"):
                            add(item["path"], path)
            if doc["kind"] == "ApplicationSet":
                spec = ((spec.get("template") or {}).get("spec")) or {}
            for src in [spec.get("source") or {}, *(spec.get("sources") or [])]:
                target = src.get("path") or ""
                if "kube-ops" in str(src.get("repoURL")) and target and "{{" not in target:
                    deployed.setdefault(os.path.normpath(target), path)


def walk(folder):
    folder = os.path.normpath(folder)
    if folder in reached or not os.path.isdir(folder):
        return
    reached.add(folder)
    for name in ("kustomization.yaml", "kustomization.yml", "Kustomization"):
        path = os.path.join(folder, name)
        if os.path.isfile(path):
            for doc in load(path):
                for key in ("resources", "components", "bases"):
                    for item in doc.get(key) or []:
                        walk(os.path.join(folder, item))


for root in roots:
    walk(root)
missing = sorted(p for p in deployed if os.path.isdir(p) and p not in reached)
for p in missing:
    print(f"uncovered path={p} declared_in={deployed[p]}")
print(f"deployed={len(deployed)} reached={len(reached)}")
sys.exit(1 if missing else 0)
PY
mapfile -t roots < <(bash scripts/check-sensitive-objects.sh --roots)
((${#roots[@]} > 40)) || fail "roots=${#roots[@]}"
run() { python3 "$tmp/roots.py" "$@"; }
out="$(run "${roots[@]}")" || fail "$out
Ajouter le chemin a la liste declared de scripts/check-sensitive-objects.sh."
deployed="$(sed -nE 's/^deployed=([0-9]+) .*/\1/p' <<<"$out")"
((${deployed:-0} > 60)) || fail "lecteur : $out"
# Temoins : sans l'une de ces racines, le test doit nommer le chemin.
for removed in k8s/optional/lasuite k8s/optional k8s/previews/guardrails k8s/bootstrap/infra-root k8s/infrastructure/auth k8s/applications/web; do
  kept=(); for r in "${roots[@]}"; do [[ $r == "$removed" ]] || kept+=("$r"); done
  got="$(run "${kept[@]}")" && fail "case=$removed not_seen"
  grep -q "^uncovered path=$removed" <<<"$got" || fail "case=$removed out=$got"
done
echo "SENSITIVE_ROOTS_TEST=PASS $out"
