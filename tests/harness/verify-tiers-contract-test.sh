#!/usr/bin/env bash
# PLT-657 : contrat du fichier verify.yaml (paliers de verification de kube-ops).
# PLT-662 : le runner `verify` d'agent-harness ne lit qu'un sous-ensemble YAML
# (ni scalaire en bloc, ni ancre, ni alias, ni tag) : ce contrat refuse ces
# formes, que le test de PLT-657 laissait passer.
#
# Le runner d'agent-harness (`verify --tier N`) lit `verify.yaml` a la racine du
# depot. Ce test prouve, sans cluster et sans reseau, que :
#   - le fichier existe et se parse ;
#   - le fichier reste dans le sous-ensemble YAML du runner (un `run: >-`
#     leve `ConfigError` chez le runner avant la premiere commande du palier) ;
#   - le fichier suit le schema canonique (agent-harness docs/verification.md) :
#     map `tiers.p1..p3`, `checks`, `budget`, aucune cle inconnue ;
#   - les budgets des checks tiennent dans le budget du palier (paliers croissants) ;
#   - chaque commande de palier existe deja dans le depot, jamais inventee ;
#   - un palier statique ne lance ni acces cluster ni appel reseau ;
#   - une commande est analysee invocation par invocation : un separateur en ouvre
#     une nouvelle, qui doit respecter la liste blanche, et une invocation `bash -n`
#     ne peut nommer qu'un fichier (`bash -n A B` n'en parse que A).
#
# La liste blanche des scripts d'un palier statique est explicite : l'ajouter exige
# une revue. Outils : `yq` (scripts/ci-install-tools.sh) et `python3` (stdlib seul).
#
# Compatibilite avec le VRAI runner : agent-harness est prive et la CI de ce depot
# n'a aucun acces a ce depot ; son code n'est donc pas recopie ici. Avec
# `AGENT_HARNESS_DIR=<clone d'agent-harness>`, ce test charge `verify.py` au SHA
# epingle (`runner_sha`), lui fait lire `verify.yaml` et les fixtures du
# sous-ensemble, et compare sa lecture a celle de `yq`. Sans cette variable :
# `VERIFY_RUNNER_COMPAT=NOT_TESTED` (jamais un PASS).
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
# Taches mise admises dans un palier (PLT-941) : liste blanche, revue explicite a chaque ajout.
# mise.toml compte plus de taches que l'ancien justfile (argo-orphan-compare, policy-baseline-update...) :
# une liste d'interdits laisserait passer toute tache nouvelle.
STATIC_MISE_TASKS = {"check", "policy-check", "docs-check"}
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
        if token in ("mise", "./bin/mise"):
            # PLT-941 : seule forme admise `mise run <tache>`, sans argument. Un autre verbe (`exec`, `x`,
            # `shell`, `tasks run`) lancerait une commande arbitraire hors de la liste blanche.
            verb = parts[index] if index < len(parts) else ""
            task = parts[index + 1] if index + 1 < len(parts) else ""
            index += 2
            if verb != "run":
                error("mise_verb_not_allowed", tier=tier_id, step=step_id, verb=verb)
                continue
            if index < len(parts) and parts[index] not in ("&&", "||", ";", "|"):
                error("mise_task_arguments", tier=tier_id, step=step_id, task=task)
            mise_toml = open(os.path.join(repo, "mise.toml"), encoding="utf-8").read()
            if not re.search(r"(?m)^\[tasks\." + re.escape(task) + r"\]\s*$", mise_toml):
                error("missing_mise_task", tier=tier_id, step=step_id, task=task)
            if task not in STATIC_MISE_TASKS:
                error("mise_task_not_allowed", tier=tier_id, step=step_id, task=task)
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

    previous_budget = 0
    for tier_id, tier in sorted(tiers.items()):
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
        if budget <= previous_budget:
            error("budget_not_increasing", tier=tier_id, budget=budget, previous=previous_budget)
        previous_budget = budget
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
dump("not_increasing", lambda broken: broken["tiers"]["p2"].update(budget=15))
dump("over_contract", lambda broken: broken["tiers"]["p1"].update(budget=16))
dump("legacy_shape", lambda broken: broken.update(tiers=list(broken["tiers"].values())))
dump("unknown_check_key", lambda broken: broken["tiers"]["p1"]["checks"][0].update(budget_seconds=5))
dump("mise_exec", lambda broken: broken["tiers"]["p1"]["checks"][0].update(run="mise exec -- kubectl get pods"))
dump("mise_unknown_task", lambda broken: broken["tiers"]["p1"]["checks"][0].update(run="mise run does-not-exist"))
dump("mise_cluster_task", lambda broken: broken["tiers"]["p1"]["checks"][0].update(run="mise run kube-access-check"))
dump("mise_unlisted_task", lambda broken: broken["tiers"]["p1"]["checks"][0].update(run="mise run argo-orphan-compare"))
dump("mise_arguments", lambda broken: broken["tiers"]["p1"]["checks"][0].update(run="mise run check -- --anything"))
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
expect_failure mise_exec mise_verb_not_allowed
expect_failure mise_unknown_task missing_mise_task
expect_failure mise_cluster_task mise_task_not_allowed
expect_failure mise_unlisted_task mise_task_not_allowed
expect_failure mise_arguments mise_task_arguments
expect_failure legacy_shape missing_tiers
expect_failure unknown_check_key unknown_check_keys
expect_failure not_increasing budget_not_increasing
expect_failure over_contract tier_budget_exceeds_contract

# --- fixtures negatives du sous-ensemble YAML ----------------------------------
# Elles sont derivees du verify.yaml reel : une fixture qui ne diverge plus du
# contrat reels ne prouverait rien. Chacune rejoue une forme que le runner
# d'agent-harness refuse (PLT-662).
python3 -I - "$verify_file" "$work" <<'PY'
import re
import sys

text = open(sys.argv[1], encoding="utf-8").read()
output = sys.argv[2]
RUN_RE = re.compile(r'^(?P<indent>[ \t]*)run:[ \t]*"(?P<value>.*)"[ \t]*$', re.MULTILINE)
match = RUN_RE.search(text)
if match is None:
    sys.exit("aucune commande entre guillemets dans verify.yaml")
indent, value = match.group("indent"), match.group("value")


def replace_run(content, replacement):
    found = RUN_RE.search(content)
    return content[:found.start()] + replacement + content[found.end():]


def write(name, content):
    with open(f"{output}/{name}.yaml", "w", encoding="utf-8") as handle:
        handle.write(content)


# 1. Scalaire en bloc : le `>-` que le runner refuse.
write("block_scalar", replace_run(text, f"{indent}run: >-\n{indent}  {value}"))
# 2. Ancre : `&nom` devant la valeur.
write("anchor", replace_run(text, f'{indent}run: &commande "{value}"'))
# 3. Tag : `!!str` devant la valeur.
write("tag", replace_run(text, f'{indent}run: !!str "{value}"'))
# 4. Alias : `*nom` qui reprend une ancre declaree dans le meme fichier.
anchored = text.replace("base: origin/main\n", "base: &base origin/main\n", 1)
if anchored == text:
    sys.exit("ligne `base: origin/main` absente de verify.yaml")
write("alias", replace_run(anchored, f"{indent}run: *base"))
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

# --- compatibilite avec le runner canonique d'agent-harness (SHA epingle) ------
runner_sha=d9e37abf63b55362b5f23b9a3f83c96128454d2e
if [ -z "${AGENT_HARNESS_DIR:-}" ]; then
  echo 'VERIFY_RUNNER_COMPAT=NOT_TESTED reason=AGENT_HARNESS_DIR_unset (depot prive)'
else
  git -C "$AGENT_HARNESS_DIR" show "$runner_sha:plugins/harness-core/scripts/verify.py" >"$work/verify_runner.py" || {
    echo "VERIFY_RUNNER_COMPAT=BLOCKED reason=runner_sha_unavailable sha=$runner_sha" >&2
    exit 2
  }
  out="$(python3 -I - "$work" "$verify_file" 2>&1 <<'PY'
import importlib.util
import json
import sys

work, verify_file = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("verify_runner", f"{work}/verify_runner.py")
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


# Une seule lecture fait foi : celle de yq (controles ci-dessus) doit etre celle du runner.
parsed = runner.parse_yaml(read(verify_file))
if parsed != json.loads(read(f"{work}/verify.json")):
    sys.exit("reason=parser_divergence")
config = runner.load_config(read(verify_file))
for name in ("block_scalar", "anchor", "alias", "tag"):
    try:
        runner.load_config(read(f"{work}/{name}.yaml"))
    except runner.ConfigError as error:
        if "hors du sous-ensemble" not in str(error):
            sys.exit(f"reason=fixture_wrong_reason name={name} error={error}")
    else:
        sys.exit(f"reason=fixture_accepted_by_runner name={name}")
checks = sum(len(tier["checks"]) for tier in config["tiers"].values())
print(f"tiers={len(config['tiers'])} checks={checks} fixtures_refused=4")
PY
  )" || fail "reason=runner_incompatible detail=$(tr '\n' ' ' <<<"$out")"
  echo "VERIFY_RUNNER_COMPAT=PASS sha=$runner_sha $out"
fi

echo "VERIFY_TIERS_CONTRACT_TEST=PASS"
