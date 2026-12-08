#!/usr/bin/env bash
# PLT-827 : la spécification de migration des secrets est un plan : elle nomme des
# générateurs ESO, des manifestes et des entrées du baseline Kyverno. Un plan qui
# cite un manifeste absent envoie l'implémenteur après quelque chose qui n'existe
# plus, et une affirmation de retrait que le dépôt contredit est une fausse preuve.
#
# Ce contrôle compare les affirmations de `docs/architecture/secrets-migration-spec.md`
# avec l'arbre du dépôt, sans réseau, sans cluster, sans écriture dans le dépôt :
#
#   R1 rule5-generator-missing : le contrat de test du lot 0 (refus d'un générateur
#       T6) ne peut citer que des générateurs qui existent sous k8s/.
#   R2 retired-generator-present : un générateur que la spécification déclare
#       « retiré » doit être absent de k8s/.
#   R3 retired-path-present : un chemin que la spécification déclare « retiré » doit
#       être absent du dépôt.
#   R4 baseline-entry-present : une entrée de baseline que la spécification dit
#       avoir retirée doit être absente de policy/baseline.tsv.
#
# Usage : bash tests/harness/secrets-migration-spec-contract-test.sh
# Statique : mktemp, pas de port fixe, aucune écriture dans le dépôt.
set -euo pipefail
cd "$(dirname "$0")/../.."

SPEC="docs/architecture/secrets-migration-spec.md"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/analyze.py" <<'PYEOF'
#!/usr/bin/env python3
"""Compare the claims of the secrets migration specification with the tree."""

import argparse
import os
import re
import sys

BACKTICK = re.compile(r"`([^`\n]+)`")
GENERATOR = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)+$")
# « retiré », « retirée », « retirés », « retirées » : un état, pas un infinitif
# (« retirer une mention », « retire la ligne »).
RETIRED = re.compile(r"\b(retiré|retirée|retirés|retirées)\b", re.IGNORECASE)
REFUSAL = "Refus d'un générateur"
NEW_ITEM = re.compile(r"^\s*\d+\.\s")
BASELINE_REL = os.path.join("policy", "baseline.tsv")


def read(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read()
    except OSError:
        return ""


def manifests(root):
    base = os.path.join(root, "k8s")
    for dirpath, _dirs, files in os.walk(base):
        for name in sorted(files):
            if name.endswith((".yaml", ".yml")):
                yield os.path.join(dirpath, name)


def name_exists(root, name):
    """True when a manifest of k8s/ declares an object of that name."""
    pattern = re.compile(r"^\s*name:\s*%s\s*$" % re.escape(name), re.MULTILINE)
    return any(pattern.search(read(path)) for path in manifests(root))


def key_exists(root, name):
    """True when the token is a mapping key of a manifest (a template key), not an object name."""
    pattern = re.compile(r"^\s*%s:\s" % re.escape(name), re.MULTILINE)
    return any(pattern.search(read(path)) for path in manifests(root))


def path_token(token):
    """The token as a path under k8s/, or None when it does not name one."""
    if not token.startswith("k8s/"):
        return None
    if "/" not in token[len("k8s/"):].strip("/"):
        return None  # `k8s/` alone is a prefix, not a path
    return token


def baseline_entries(root):
    """The names the baseline lists : a line is <policy><TAB><ns>/<Kind>/<name>."""
    names = set()
    for line in read(os.path.join(root, BASELINE_REL)).splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        for field in line.split("\t"):
            field = field.strip()
            if field:
                names.add(field.split("/")[-1])
    return names


def contexts(line):
    """Yield the (token, context) pairs of a line.

    The context of a token is the text between it and the next backticked token: it
    carries what the line says about that token alone.
    """
    matches = list(BACKTICK.finditer(line))
    for index, match in enumerate(matches):
        end = matches[index + 1].start() if index + 1 < len(matches) else len(line)
        yield match.group(1), line[match.end():end]


def refusal_clause(lines):
    """Indexes of the clause that states the refusal of a T6 generator.

    The clause starts on the line that states the refusal and runs until the next
    numbered item or the next blank line: the generators it cites are the ones the
    lot 0 test must accept or refuse.
    """
    for index, line in enumerate(lines):
        if REFUSAL not in line:
            continue
        clause = [index]
        for follower in range(index + 1, len(lines)):
            text = lines[follower]
            if not text.strip() or NEW_ITEM.match(text):
                break
            clause.append(follower)
        return clause
    return []


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--spec", required=True)
    parser.add_argument("--root", required=True)
    args = parser.parse_args()

    lines = read(args.spec).splitlines()
    errors = []

    # R1 : le contrat de test du lot 0 ne cite que des générateurs existants.
    for index in refusal_clause(lines):
        for token, _context in contexts(lines[index]):
            if not GENERATOR.match(token):
                continue
            if key_exists(args.root, token):
                continue  # a template key, not an object name
            if not name_exists(args.root, token):
                errors.append("R1 rule5-generator-missing line=%d token=%s" % (index + 1, token))

    # R2, R3, R4 : ce que la spécification déclare retiré doit avoir disparu.
    baseline = baseline_entries(args.root)
    for index, line in enumerate(lines):
        for token, context in contexts(line):
            retired = bool(RETIRED.search(context))
            if GENERATOR.match(token):
                if retired and name_exists(args.root, token):
                    errors.append("R2 retired-generator-present line=%d token=%s" % (index + 1, token))
                if retired and "baseline" in line and token in baseline:
                    errors.append("R4 baseline-entry-present line=%d token=%s" % (index + 1, token))
            path = path_token(token)
            if path and retired and os.path.exists(os.path.join(args.root, path)):
                errors.append("R3 retired-path-present line=%d path=%s" % (index + 1, path))

    for error in errors:
        print(error)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
PYEOF

fail() { echo "SECRETS_MIGRATION_SPEC_CONTRACT=FAIL $*" >&2; exit 1; }

# ---------------------------------------------------------------------------------------------
# Arbre réel : la spécification et le dépôt doivent s'accorder.
# ---------------------------------------------------------------------------------------------
if ! out="$(python3 -I "$tmp/analyze.py" --spec "$SPEC" --root . 2>&1)"; then
  printf '%s\n' "$out" >&2
  fail "reason=spec_claims_do_not_match_the_tree spec=$SPEC"
fi

# ---------------------------------------------------------------------------------------------
# Fixtures : chaque règle doit être refusée sur une entrée qui la viole.
# ---------------------------------------------------------------------------------------------
fixture="$tmp/fixture"
mkdir -p "$fixture/k8s/applications/demo" "$fixture/policy"
cat >"$fixture/k8s/applications/demo/generator.yaml" <<'YAML'
apiVersion: generators.external-secrets.io/v1alpha1
kind: Password
metadata:
  name: live-generator
  namespace: demo
spec:
  length: 32
YAML
printf 'platform-baseline-drop-all-capabilities\tdemo/Deployment/live-generator\n' >"$fixture/policy/baseline.tsv"

expect_rule() { # <regle> <specification> <raison>
  local rule="$1" spec="$2" reason="$3" out
  if out="$(python3 -I "$tmp/analyze.py" --spec "$spec" --root "$fixture" 2>&1)"; then
    fail "reason=$reason detail=violation_accepted"
  fi
  if ! grep -q "^$rule " <<<"$out"; then
    printf '%s\n' "$out" >&2
    fail "reason=$reason detail=rule_not_reported out=$out"
  fi
}

cat >"$tmp/spec-r1.md" <<'MD'
5. Refus d'un générateur dont une clé de template correspond à `ENCRYPT` (T6). `ghost-generator` passe.
MD
expect_rule "R1 rule5-generator-missing" "$tmp/spec-r1.md" "fixture_missing_generator_accepted"

cat >"$tmp/spec-r2.md" <<'MD'
Le générateur `live-generator` (**retiré** : le système a disparu) reste cité.
MD
expect_rule "R2 retired-generator-present" "$tmp/spec-r2.md" "fixture_retired_generator_present_accepted"

cat >"$tmp/spec-r3.md" <<'MD'
Le manifeste `k8s/applications/demo/generator.yaml` (**retiré** : le dossier n'existe plus) reste cité.
MD
expect_rule "R3 retired-path-present" "$tmp/spec-r3.md" "fixture_retired_path_present_accepted"

cat >"$tmp/spec-r4.md" <<'MD'
| `policy/baseline.tsv` | retirer l'entrée `live-generator` — **fait** : son entrée a été retirée du baseline |
MD
expect_rule "R4 baseline-entry-present" "$tmp/spec-r4.md" "fixture_baseline_entry_present_accepted"

# Une spécification d'accord avec l'arbre est acceptée.
cat >"$tmp/spec-ok.md" <<'MD'
5. Refus d'un générateur dont une clé de template correspond à `ENCRYPT` (T6). `live-generator` passe.

Le générateur `ghost-generator` (**retiré** : le système a disparu) n'existe plus.
MD
if ! python3 -I "$tmp/analyze.py" --spec "$tmp/spec-ok.md" --root "$fixture" >"$tmp/ok.out" 2>&1; then
  cat "$tmp/ok.out" >&2
  fail "reason=fixture_consistent_spec_rejected"
fi

echo "SECRETS_MIGRATION_SPEC_CONTRACT=PASS (self-test ok: 4 negative fixtures; spec and tree agree)"
