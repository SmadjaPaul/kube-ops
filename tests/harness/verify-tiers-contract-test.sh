#!/usr/bin/env bash
# PLT-657 : contrat du fichier verify.yaml (paliers de verification de kube-ops).
#
# Le runner d'agent-harness (`verify --tier N`) lit `verify.yaml` a la racine du
# depot. Ce test prouve, sans cluster et sans reseau, que :
#   - le fichier existe et se parse ;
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

# Validateur partage : le meme programme est rejoue sur des fixtures negatives
# pour prouver qu'il refuse un verify.yaml incoherent.
cat >"$work/validate.py" <<'PY'
"""Valide le contrat verify.yaml de kube-ops (PLT-657), en JSON."""

import json
import os
import re
import sys

EXPECTED_TIERS = {"p1": 15, "p2": 60, "p3": 600}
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
    if set(document) - {"version", "base", "always_all", "tiers"}:
        error("unknown_document_keys")
    tiers = document.get("tiers")
    if not isinstance(tiers, dict):
        error("missing_tiers", path=path)
        return
    if set(tiers) != set(EXPECTED_TIERS):
        error("unexpected_tiers", expected=list(EXPECTED_TIERS), found=list(tiers))

    for tier_id, tier in tiers.items():
        if not isinstance(tier, dict):
            error("tier_not_a_mapping", tier=tier_id)
            continue
        if set(tier) - {"budget", "checks"}:
            error("unknown_tier_keys", tier=tier_id)
        budget = tier.get("budget")
        if not positive_int(budget):
            error("invalid_tier_budget", tier=tier_id, budget=budget)
            budget = 0
        if budget > EXPECTED_TIERS.get(tier_id, 0):
            error("tier_budget_exceeds_contract", tier=tier_id, budget=budget)
        steps = tier.get("checks")
        if not isinstance(steps, list) or not steps:
            error("missing_steps", tier=tier_id)
            continue
        total = 0
        seen = set()
        for step in steps:
            if not isinstance(step, dict):
                error("step_not_a_mapping", tier=tier_id)
                continue
            if set(step) - {"name", "run", "requires", "budget", "timeout"}:
                error("unknown_check_keys", tier=tier_id)
            step_id = step.get("name")
            if not isinstance(step_id, str) or not re.fullmatch(r"[A-Za-z0-9._:-]+", step_id):
                error("missing_step_id", tier=tier_id)
            elif step_id in seen:
                error("duplicate_step_id", tier=tier_id, step=step_id)
            else:
                seen.add(step_id)
            requires = step.get("requires")
            if not isinstance(requires, list) or not requires or not all(
                isinstance(item, str) and item.strip() for item in requires
            ):
                error("invalid_requires", tier=tier_id, step=step_id)
            command = step.get("run")
            if not isinstance(command, str) or not command.strip():
                error("missing_step_command", tier=tier_id, step=step_id)
            else:
                check_command(command, tier_id, step_id, repo)
            step_budget = step.get("budget")
            if not positive_int(step_budget):
                error("invalid_step_budget", tier=tier_id, step=step_id, budget=step_budget)
            else:
                total += step_budget
            if "timeout" in step and not positive_int(step["timeout"]):
                error("invalid_step_timeout", tier=tier_id, step=step_id)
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
    steps = sum(len(tier["checks"]) for tier in document["tiers"].values())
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


dump("overflow", lambda broken: broken["tiers"]["p1"].update(budget=1))
dump("missing_path", lambda broken: broken["tiers"]["p1"]["checks"][0].update(run="bash scripts/does-not-exist.sh"))
dump("cluster_access", lambda broken: broken["tiers"]["p1"]["checks"][0].update(run="kubectl get pods"))
dump("missing_tier", lambda broken: broken["tiers"].pop("p3"))
dump("chained_script", lambda broken: broken["tiers"]["p1"]["checks"][0].update(run="bash -n scripts/check-harness-negations.sh && bash scripts/app-test.sh"))
dump("legacy_shape", lambda broken: broken.update(tiers=list(broken["tiers"].values())))
dump("unknown_check_key", lambda broken: broken["tiers"]["p1"]["checks"][0].update(budget_seconds=5))
dump("multi_file_syntax", lambda broken: broken["tiers"]["p1"]["checks"][0].update(run="bash -n scripts/check-agent-harness-contract.sh scripts/check-v1-active-contract.sh"))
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
expect_failure legacy_shape missing_tiers
expect_failure unknown_check_key unknown_check_keys

echo "VERIFY_TIERS_CONTRACT_TEST=PASS"
