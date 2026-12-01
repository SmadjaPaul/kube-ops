#!/usr/bin/env bash
# PLT-657 : contrat du fichier verify.yaml (paliers de verification de kube-ops).
# PLT-662 : le runner `verify` d'agent-harness ne lit qu'un sous-ensemble YAML
# (ni scalaire en bloc, ni ancre, ni alias, ni tag) : ce contrat refuse ces
# formes, que le test de PLT-657 laissait passer.
#
# Le runner d'agent-harness (`verify --tier N`) lit `verify.yaml` a la racine du
# depot. Ce test prouve, sans cluster et sans reseau, que :
#   - le fichier existe et se parse ;
#   - le fichier reste dans le sous-ensemble YAML du runner (un `description: >-`
#     leve `ConfigError` chez le runner avant la premiere commande du palier) ;
#   - les paliers P1 a P3 sont declares, avec un budget de duree et des etapes ;
#   - les budgets des etapes tiennent dans le budget du palier (paliers croissants) ;
#   - chaque commande de palier existe deja dans le depot, jamais inventee ;
#   - un palier statique ne lance ni acces cluster ni appel reseau ;
#   - une commande est analysee invocation par invocation : un separateur en ouvre
#     une nouvelle, qui doit respecter la liste blanche, et une invocation `bash -n`
#     ne peut nommer qu'un fichier (`bash -n A B` n'en parse que A).
#
# La liste blanche des scripts d'un palier statique est explicite : l'ajouter exige
# une revue. Outils : `yq` (scripts/ci-install-tools.sh) et `python3` (stdlib seul).
#
# Usage : bash tests/harness/verify-tiers-contract-test.sh
# Codes de retour : 0 PASS, 1 FAIL, 2 BLOCKED (outil absent).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/verify-tiers-contract-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT

fail() {
  echo "VERIFY_TIERS_CONTRACT_TEST=FAIL $*" >&2
  exit 1
}

command -v yq >/dev/null 2>&1 || {
  echo 'VERIFY_TIERS_CONTRACT_TEST=BLOCKED missing_tool=yq (voir scripts/ci-install-tools.sh)' >&2
  exit 2
}

verify_file="$repo_root/verify.yaml"
[ -f "$verify_file" ] || fail "reason=missing_verify_file path=verify.yaml"
yq -o=json '.' "$verify_file" >"$work/verify.json" || fail "reason=unreadable_verify_yaml path=verify.yaml"

# --- sous-ensemble YAML : ce que le runner `verify` d'agent-harness refuse ---
# Le runner (`plugins/harness-core/scripts/verify.py`) charge `verify.yaml` avec
# un parseur restrictif : ni ancre, ni alias, ni tag, ni scalaire en bloc (`>`,
# `>-`, `|`, `|-`). Un `description: >-` leve `ConfigError` avant la premiere
# commande du palier (PLT-662). Le controle lit le fichier brut : une fois
# resolu, un bloc litteral n'est plus qu'une chaine, la forme a disparu.
cat >"$work/yaml_subset.py" <<'PY'
"""Refuse le sous-ensemble YAML que le runner `verify` d'agent-harness refuse (PLT-662).

Le runner d'agent-harness (`plugins/harness-core/scripts/verify.py`) charge
`verify.yaml` avec un parseur volontairement restrictif : ni ancre, ni alias, ni
tag, ni scalaire en bloc (`>`, `>-`, `|`, `|-`). Un `description: >-` leve
`ConfigError` avant la premiere commande du palier.

Le controle lit le fichier brut : une fois resolu, un bloc litteral n'est plus
qu'une chaine, la forme d'origine a disparu.

Usage : python3 -I yaml_subset.py <fichier.yaml>
Codes de retour : 0 sous-ensemble accepte, 1 violation, 2 usage ou fichier illisible.
"""

import os
import re
import sys

# Scalaire en bloc : `>`, `>-`, `>+`, `>2`, `|`, `|-`, `|+`, `|2`.
BLOCK_SCALAR_RE = re.compile(r"^[|>][0-9]*[-+]?$")
# Propriete YAML en tete de noeud : ancre `&nom`, alias `*nom`, tag `!tag`.
PROPERTY_RE = re.compile(r"^([&*!])\S*")
PROPERTY_KIND = {"&": "anchor", "*": "alias", "!": "tag"}


def strip_comment(text):
    """Retire le commentaire de fin de ligne (un `#` hors guillemets)."""
    quote = None
    index = 0
    while index < len(text):
        char = text[index]
        if quote:
            if char == quote:
                if index + 1 < len(text) and text[index + 1] == quote:
                    index += 2
                    continue
                quote = None
            index += 1
            continue
        if char in "\"'":
            quote = char
            index += 1
            continue
        if char == "#" and (index == 0 or text[index - 1] in " \t"):
            return text[:index]
        index += 1
    return text


def find_separator(text):
    """Indice du `:` qui separe la cle de sa valeur, -1 si la ligne n'en a pas."""
    quote = None
    index = 0
    while index < len(text):
        char = text[index]
        if quote:
            if char == quote:
                if index + 1 < len(text) and text[index + 1] == quote:
                    index += 2
                    continue
                quote = None
            index += 1
            continue
        if char in "\"'":
            quote = char
            index += 1
            continue
        if char == ":" and (index + 1 == len(text) or text[index + 1] in " \t"):
            return index
        index += 1
    return -1


def check_value(value, number, violations):
    """Signale les proprietes YAML et les scalaires en bloc d'une valeur."""
    value = strip_comment(value).strip()
    if not value:
        return
    while True:
        match = PROPERTY_RE.match(value)
        if not match:
            break
        violations.append((PROPERTY_KIND[match.group(1)], number, value))
        value = value[match.end():].strip()
    if BLOCK_SCALAR_RE.match(value):
        violations.append(("block_scalar", number, value))


def scan(text):
    """Renvoie les violations du sous-ensemble, dans l'ordre du fichier."""
    violations = []
    block_indent = None
    for number, raw in enumerate(text.splitlines(), start=1):
        line = raw.rstrip()
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip(" "))
        if block_indent is not None:
            # Contenu d'un scalaire en bloc : ce texte n'est plus du YAML structurel.
            if indent > block_indent:
                continue
            block_indent = None
        stripped = line.strip()
        if stripped.startswith("#"):
            continue
        # Item de sequence : `- valeur` ou `- cle: valeur`.
        content = stripped[2:].strip() if stripped.startswith("- ") else stripped
        separator = find_separator(content)
        value = content[separator + 1:] if separator >= 0 else content
        before = len(violations)
        check_value(value, number, violations)
        if len(violations) > before and violations[-1][0] == "block_scalar":
            block_indent = indent
    return violations


def main():
    if len(sys.argv) != 2:
        print("usage: yaml_subset.py <fichier.yaml>", file=sys.stderr)
        return 2
    path = sys.argv[1]
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    except OSError as error:
        print(f"reason=unreadable_file path={os.path.basename(path)}", file=sys.stderr)
        return 2
    violations = scan(text)
    if violations:
        for kind, number, value in violations:
            print(f"reason={kind} line={number} value={value}", file=sys.stderr)
        return 1
    print(f"VERIFY_YAML_SUBSET=PASS file={os.path.basename(path)}")
    return 0


sys.exit(main())
PY

out="$(python3 -I "$work/yaml_subset.py" "$verify_file" 2>&1)" ||
  fail "reason=unsupported_yaml_subset detail=$(tr '\n' ' ' <<<"$out")"
echo "$out"

# Validateur partage : le meme programme est rejoue sur des fixtures negatives
# pour prouver qu'il refuse un verify.yaml incoherent.
cat >"$work/validate.py" <<'PY'
"""Valide le contrat verify.yaml de kube-ops (PLT-657), en JSON."""

import json
import os
import re
import sys

EXPECTED_TIERS = ["P1", "P2", "P3"]
ALLOWED_EVIDENCE = {"STATIC", "CI"}
# Programmes qui sortent du STATIC : acces cluster, reseau, secret ou installation.
FORBIDDEN_PROGRAMS = {
    "kubectl", "helm", "doppler", "curl", "wget", "ssh", "scp", "gh",
    "docker", "psql", "mysql", "terraform", "tofu", "sudo",
}
# Scripts du depot admis dans un palier statique (revue explicite a chaque ajout).
STATIC_SCRIPT_ALLOWLIST = {
    "scripts/check-agent-harness-contract.sh",
    "scripts/check-v1-active-contract.sh",
    "scripts/backup-static-contract.sh",
    "scripts/check-argo-app-descriptors.sh",
    "scripts/check-argo-project-namespaces.sh",
    "scripts/check-harness-negations.sh",
    "scripts/check-documentation-integrity.mjs",
    "scripts/check-bash-tests-ci-contract.sh",
    "scripts/inventory.mjs",
    "scripts/policy-check.sh",
}
# Recettes du justfile qui demandent un cluster ou le reseau.
FORBIDDEN_JUST_RECIPES = {
    "kube-access-check", "runtime-inventory", "runtime-smoke", "investigate",
    "app-test", "status-app", "diagnose-app", "backup-audit", "verify-delivery",
    "oke-bootstrap", "post-merge-verify", "argo-orphan-inventory",
}
# Sous-chaines refusees dans une commande de palier statique.
FORBIDDEN_FRAGMENTS = ("git push", "git commit", "rm -rf /", "curl ", "wget ")
PATH_RE = re.compile(r"^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*\.(sh|mjs|py|json|ya?ml)$")

errors = []


def error(reason, **detail):
    errors.append((reason, detail))


def tokens(command):  # separateurs conserves : chaque invocation est analysee separement
    return [token for token in re.split(r"(&&|\|\||;|\|)|\s+", command) if token]


def is_repo_path(token):
    return bool(PATH_RE.match(token)) or token.startswith(("scripts/", "tests/", "k8s/"))


def check_command(command, tier_id, step_id, repo):
    parts = tokens(command)
    syntax_only, syntax_files = False, 0
    for fragment in FORBIDDEN_FRAGMENTS:
        if fragment in command:
            error("forbidden_fragment", tier=tier_id, step=step_id, fragment=fragment)
    index = 0
    while index < len(parts):
        token = parts[index]
        index += 1
        if token in ("&&", "||", ";", "|"):
            syntax_only, syntax_files = False, 0
            continue
        if token == "bash" and index < len(parts) and parts[index] == "-n":
            syntax_only, syntax_files = True, 0
            index += 1
            continue
        if token in FORBIDDEN_PROGRAMS:
            error("forbidden_program", tier=tier_id, step=step_id, token=token)
            continue
        if token == "npm" and index < len(parts) and parts[index] == "run":
            index += 1
            script = parts[index] if index < len(parts) else ""
            index += 1
            package = json.load(open(os.path.join(repo, "package.json"), encoding="utf-8"))
            if script not in package.get("scripts", {}):
                error("missing_npm_script", tier=tier_id, step=step_id, script=script)
            continue
        if token == "just":
            recipe = parts[index] if index < len(parts) else ""
            index += 1
            justfile = open(os.path.join(repo, ".justfile"), encoding="utf-8").read()
            if not re.search(r"(?m)^" + re.escape(recipe) + r"(\s|:)", justfile):
                error("missing_just_recipe", tier=tier_id, step=step_id, recipe=recipe)
            if recipe in FORBIDDEN_JUST_RECIPES:
                error("forbidden_just_recipe", tier=tier_id, step=step_id, recipe=recipe)
            continue
        if not is_repo_path(token):
            continue
        if not os.path.isfile(os.path.join(repo, token)):
            error("missing_repo_path", tier=tier_id, step=step_id, path=token)
        elif syntax_only:
            syntax_files += 1
            if syntax_files > 1:
                error("multiple_files_syntax_check", tier=tier_id, step=step_id, path=token)
        elif token.startswith("scripts/") and token not in STATIC_SCRIPT_ALLOWLIST:
            error("script_not_allowed", tier=tier_id, step=step_id, path=token)


def positive_int(value):
    return isinstance(value, int) and not isinstance(value, bool) and value > 0


def validate(path, repo):
    with open(path, encoding="utf-8") as handle:
        document = json.load(handle)
    if not isinstance(document, dict):
        error("not_a_mapping", path=path)
        return
    if document.get("version") != 1:
        error("unsupported_version", version=document.get("version"))
    tiers = document.get("tiers")
    if not isinstance(tiers, list):
        error("missing_tiers", path=path)
        return
    identifiers = [tier.get("id") for tier in tiers if isinstance(tier, dict)]
    if identifiers != EXPECTED_TIERS:
        error("unexpected_tiers", expected=EXPECTED_TIERS, found=identifiers)

    previous_budget = 0
    for tier in tiers:
        if not isinstance(tier, dict):
            error("tier_not_a_mapping")
            continue
        tier_id = tier.get("id")
        for field in ("name", "description"):
            value = tier.get(field)
            if not isinstance(value, str) or not value.strip():
                error("missing_tier_field", tier=tier_id, field=field)
        if tier.get("evidence") not in ALLOWED_EVIDENCE:
            error("invalid_evidence", tier=tier_id, evidence=tier.get("evidence"))
        requires = tier.get("requires")
        if not isinstance(requires, list) or not requires or not all(
            isinstance(item, str) and item.strip() for item in requires
        ):
            error("invalid_requires", tier=tier_id)
        budget = tier.get("budget_seconds")
        if not positive_int(budget):
            error("invalid_tier_budget", tier=tier_id, budget=budget)
            budget = 0
        if budget <= previous_budget:
            error("budget_not_increasing", tier=tier_id, budget=budget, previous=previous_budget)
        previous_budget = budget

        steps = tier.get("steps")
        if not isinstance(steps, list) or not steps:
            error("missing_steps", tier=tier_id)
            continue
        total = 0
        seen = set()
        for step in steps:
            if not isinstance(step, dict):
                error("step_not_a_mapping", tier=tier_id)
                continue
            step_id = step.get("id")
            if not isinstance(step_id, str) or not step_id.strip():
                error("missing_step_id", tier=tier_id)
            elif step_id in seen:
                error("duplicate_step_id", tier=tier_id, step=step_id)
            else:
                seen.add(step_id)
            name = step.get("name")
            if not isinstance(name, str) or not name.strip():
                error("missing_step_name", tier=tier_id, step=step_id)
            command = step.get("run")
            if not isinstance(command, str) or not command.strip():
                error("missing_step_command", tier=tier_id, step=step_id)
            else:
                check_command(command, tier_id, step_id, repo)
            step_budget = step.get("budget_seconds")
            if not positive_int(step_budget):
                error("invalid_step_budget", tier=tier_id, step=step_id, budget=step_budget)
            else:
                total += step_budget
        if total > budget:
            error("step_budget_overflows_tier", tier=tier_id, steps=total, budget=budget)


def main():
    if len(sys.argv) != 3:
        print("usage: validate.py <verify.json> <repo_root>", file=sys.stderr)
        return 2
    path, repo = sys.argv[1], sys.argv[2]
    try:
        validate(path, repo)
    except (OSError, ValueError) as error:
        print(f"unreadable_verify_yaml error={error}", file=sys.stderr)
        return 1
    if errors:
        for reason, detail in errors:
            rendered = " ".join(f"{key}={value}" for key, value in detail.items())
            print(f"reason={reason} {rendered}".rstrip(), file=sys.stderr)
        return 1
    document = json.load(open(path, encoding="utf-8"))
    steps = sum(len(tier["steps"]) for tier in document["tiers"])
    print(f"VERIFY_TIERS=PASS tiers={len(document['tiers'])} steps={steps}")
    return 0


sys.exit(main())
PY

out="$(python3 -I "$work/validate.py" "$work/verify.json" "$repo_root" 2>&1)" ||
  fail "reason=invalid_verify_yaml detail=$(tr '\n' ' ' <<<"$out")"
echo "$out"

# --- fixtures negatives : le validateur doit refuser un fichier incoherent ------
# Elles sont derivees du fichier reel : une fixture qui ne diverge plus du
# contrat reels ne prouverait rien.
python3 -I - "$work/verify.json" "$work" <<'PY'
import copy
import json
import sys

document = json.load(open(sys.argv[1], encoding="utf-8"))
output = sys.argv[2]


def dump(name, mutate):
    broken = copy.deepcopy(document)
    mutate(broken)
    with open(f"{output}/{name}.json", "w", encoding="utf-8") as handle:
        json.dump(broken, handle, indent=2)


dump("overflow", lambda broken: broken["tiers"][0].update(budget_seconds=1))
dump("missing_path", lambda broken: broken["tiers"][0]["steps"][0].update(run="bash scripts/does-not-exist.sh"))
dump("cluster_access", lambda broken: broken["tiers"][0]["steps"][0].update(run="kubectl get pods"))
dump("missing_tier", lambda broken: broken.update(tiers=broken["tiers"][:2]))
dump("chained_script", lambda broken: broken["tiers"][0]["steps"][0].update(run="bash -n scripts/check-harness-negations.sh && bash scripts/app-test.sh"))
dump("multi_file_syntax", lambda broken: broken["tiers"][0]["steps"][0].update(run="bash -n scripts/check-agent-harness-contract.sh scripts/check-v1-active-contract.sh"))
PY

expect_failure() { # <nom> <raison attendue>
  local name="$1" reason="$2" output
  if output="$(python3 -I "$work/validate.py" "$work/$name.json" "$repo_root" 2>&1)"; then
    fail "reason=fixture_accepted name=$name expected=$reason"
  fi
  grep -q "reason=$reason" <<<"$output" ||
    fail "reason=fixture_wrong_reason name=$name expected=$reason output=$(tr '\n' ' ' <<<"$output")"
}

expect_failure overflow step_budget_overflows_tier
expect_failure missing_path missing_repo_path
expect_failure cluster_access forbidden_program
expect_failure missing_tier unexpected_tiers
expect_failure chained_script script_not_allowed
expect_failure multi_file_syntax multiple_files_syntax_check

# --- fixtures negatives du sous-ensemble YAML ----------------------------------
# Elles sont derivees du verify.yaml reel : une fixture qui ne diverge plus du
# contrat reels ne prouverait rien. Chacune rejoue une forme que le runner
# d'agent-harness refuse (PLT-662).
python3 -I - "$verify_file" "$work" <<'PY'
import re
import sys

text = open(sys.argv[1], encoding="utf-8").read()
output = sys.argv[2]
DESCRIPTION_RE = re.compile(
    r'^(?P<indent>[ \t]*)description:[ \t]*"(?P<value>.*)"[ \t]*$', re.MULTILINE
)


def replace_description(content, replacement):
    match = DESCRIPTION_RE.search(content)
    if match is None:
        sys.exit("aucune description entre guillemets dans verify.yaml")
    return content[:match.start()] + replacement + content[match.end():]


def write(name, content):
    with open(f"{output}/{name}.yaml", "w", encoding="utf-8") as handle:
        handle.write(content)


match = DESCRIPTION_RE.search(text)
if match is None:
    sys.exit("aucune description entre guillemets dans verify.yaml")
indent, value = match.group("indent"), match.group("value")

# 1. Scalaire en bloc : le `>-` que le runner refuse.
write("block_scalar", replace_description(text, f"{indent}description: >-\n{indent}  {value}\n"))
# 2. Ancre : `&nom` devant la valeur.
write("anchor", replace_description(text, f'{indent}description: &palier "{value}"\n'))
# 3. Tag : `!!str` devant la valeur.
write("tag", replace_description(text, f'{indent}description: !!str "{value}"\n'))
# 4. Alias : `*nom` qui reprend une ancre declaree dans le meme fichier.
anchored = text.replace(
    "repository: kube-ops\n",
    'repository: kube-ops\npalier-partie: &palier "Description du palier"\n',
    1,
)
write("alias", replace_description(anchored, f"{indent}description: *palier\n"))
PY

expect_subset_failure() { # <nom> <raison attendue>
  local name="$1" reason="$2" output
  if output="$(python3 -I "$work/yaml_subset.py" "$work/$name.yaml" 2>&1)"; then
    fail "reason=fixture_accepted name=$name expected=$reason"
  fi
  grep -q "reason=$reason" <<<"$output" ||
    fail "reason=fixture_wrong_reason name=$name expected=$reason output=$(tr '\n' ' ' <<<"$output")"
}

expect_subset_failure block_scalar block_scalar
expect_subset_failure anchor anchor
expect_subset_failure alias alias
expect_subset_failure tag tag

echo "VERIFY_TIERS_CONTRACT_TEST=PASS"
