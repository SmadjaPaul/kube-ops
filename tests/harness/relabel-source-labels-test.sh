#!/usr/bin/env bash
# PLT-995 : tout relabeling Prometheus `keep` ou `drop` de k8s/ nomme ses
# labels sources.
#
# Pourquoi : sans `sourceLabels`, Prometheus compare la regex a une chaine vide.
# Un `keep` jette alors toutes les series de la cible et un `drop` n'en jette
# aucune, sans erreur : la cible reste `up`. Cas reel : le PodMonitor du
# node-agent Velero, donc une alerte de sauvegarde qui sonnait chaque nuit.
#
# Perimetre : fichiers YAML/JSON suivis par Git (valeurs Helm, moniteurs, patchs
# JSON6902, YAML imbrique dans une chaine) et blocs `rule { }` d'Alloy. Les
# charts vendorises (charts/) sont exclus. Hors ligne, aucune ecriture.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

python3 -c 'import yaml' 2>/dev/null || {
  echo "RELABEL_SOURCE_LABELS=BLOCKED missing_python_module=yaml" >&2
  exit 2
}

python3 -I - "$repo_root" <<'PY'
import re
import subprocess
import sys
from pathlib import Path

import yaml

ROOT = Path(sys.argv[1])
LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
ALLOY_RULE = re.compile(r"\brule\s*\{(.*?)\n\s*\}", re.S)


def walk(node, inside, where, found):
    """Ajoute a found (emplacement, conforme) pour chaque keep/drop de relabeling."""
    if isinstance(node, dict):
        if inside and str(node.get("action", "")).lower() in ("keep", "drop"):
            found.append((where, bool(node.get("sourceLabels") or node.get("source_labels"))))
        # Patch JSON6902 : le nom du champ est dans `path`, la regle dans `value`.
        patched = "relabel" in str(node.get("path", "")).lower()
        for key, value in node.items():
            hit = "relabel" in str(key).lower() or (patched and key == "value")
            walk(value, inside or hit, "%s.%s" % (where, key), found)
    elif isinstance(node, list):
        for index, value in enumerate(node):
            walk(value, inside, "%s[%d]" % (where, index), found)
    elif isinstance(node, str) and "\n" in node and "relabel" in node.lower():
        try:
            for doc in yaml.load_all(node, Loader=LOADER):
                if isinstance(doc, (dict, list)):
                    walk(doc, inside, where + "|", found)
        except yaml.YAMLError:
            pass  # texte non YAML (configuration Alloy) : lu par ALLOY_RULE


def scan(text):
    found = []
    for match in ALLOY_RULE.finditer(text):
        if re.search(r'\baction\s*=\s*"(keep|drop)"', match.group(1)):
            line = text.count("\n", 0, match.start()) + 1
            found.append(("ligne %d" % line, bool(re.search(r"\bsource_labels\s*=\s*\[\s*\"", match.group(1)))))
    if "relabel" in text.lower():
        for doc in yaml.load_all(text, Loader=LOADER):
            walk(doc, False, "", found)
    return found


# Self-test : chaque forme fautive est refusee, sa forme corrigee est acceptee.
CASES = {
    "valeurs Helm": ("metricRelabelings:\n  - {action: keep, regex: a%s}\n", ", sourceLabels: [__name__]"),
    "configuration Prometheus": ("metric_relabel_configs:\n  - {action: drop, regex: a%s}\n", ", source_labels: [__name__]"),
    "patch JSON6902": ("- {op: add, path: /spec/endpoints/0/metricRelabelings/-, value: {action: drop, regex: a%s}}\n", ", sourceLabels: [__name__]"),
    "patch en chaine": ("patch: |-\n  - op: add\n    path: /spec/endpoints/0/relabelings/-\n    value: {action: keep, regex: a%s}\n", ", sourceLabels: [__name__]"),
    "Alloy": ('config: |\n  rule {\n    action = "keep"\n    regex = "a"\n%s  }\n', '    source_labels = ["__name__"]\n'),
}
for name, (template, fix) in CASES.items():
    if [ok for _, ok in scan(template % "")] != [False] or [ok for _, ok in scan(template % fix)] != [True]:
        print("RELABEL_SOURCE_LABELS=FAIL self-test : %s" % name, file=sys.stderr)
        sys.exit(1)

files = subprocess.run(
    ["git", "-C", str(ROOT), "ls-files", "-z", "--", "k8s"], check=True, capture_output=True, text=True
).stdout.split("\0")
total, problems = 0, []
for name in files:
    path = ROOT / name
    if not name.endswith((".yaml", ".yml", ".json")) or "/charts/" in name or not path.is_file():
        continue
    try:
        found = scan(path.read_text())
    except yaml.YAMLError:
        problems.append("%s : YAML illisible, relabelings non verifies" % name)
        continue
    total += len(found)
    problems += ["%s %s : keep/drop sans sourceLabels" % (name, where) for where, ok in found if not ok]
if not total:
    problems.append("aucun relabeling keep/drop trouve : le controle ne lit plus rien")
for problem in problems:
    print("RELABEL_SOURCE_LABELS=FAIL %s" % problem, file=sys.stderr)
if problems:
    sys.exit(1)
print("RELABEL_SOURCE_LABELS=PASS rules=%d" % total)
PY
