#!/usr/bin/env bash
# PLT-1064 : registre des objets sensibles du rendu Git. Droits, routes publiques, exceptions de politique et
# ressources payantes (regles : policy/static/sensitive.yaml) doivent figurer dans policy/sensitive.tsv par une
# empreinte de leur nom et de leur contenu. Un objet ajoute ou modifie sans sa ligne echoue. Le registre est un chemin reserve :
# le merge d'un tel changement revient donc a Paul. Appele par scripts/policy-check.sh, sans acces cluster.
#
#   scripts/check-sensitive-objects.sh [racine...]   echec sur tout objet hors registre (defaut : toutes les racines)
#   scripts/check-sensitive-objects.sh --update      reecrit le registre (toutes les racines)
#   scripts/check-sensitive-objects.sh --roots       liste les racines jugees
#
# Un objet inscrit depuis la base est nomme dans la sortie et, en CI, dans une annotation et le resume du job : le
# registre ne contient que des empreintes. Base : HEAD^1 en CI (merge de la PR, ou commit precedent de main), sinon
# le point de depart de la branche ; SENSITIVE_BASE la remplace dans les tests.
#
# Les racines hors V1 (bootstrap, clusters, optionnelles, previews ; scripts/plan/roots.txt et liste ci-dessous) sont toujours rendues : la
# selection de V1_CONTRACT_ROOTS les ignore.
set -euo pipefail
cd "$(dirname "$0")/.."
export LC_ALL=C

POLICY=policy/static/sensitive.yaml
REGISTER="${SENSITIVE_REGISTER:-policy/sensitive.tsv}"
fail() { echo "SENSITIVE_OBJECTS=FAIL $*" >&2; exit 1; }
for tool in kyverno yq; do command -v "$tool" >/dev/null 2>&1 || { echo "SENSITIVE_OBJECTS=BLOCKED missing_tool=$tool" >&2; exit 2; }; done
mode=check
[[ "${1:-}" == --roots ]] && { mode=roots; shift; }
[[ "${1:-}" == --update ]] && { mode=update; shift; (($# == 0)) || fail "update_needs_all_roots"; }

roots=("$@")
full=false
((${#roots[@]})) || {
  full=true
  mapfile -t roots < <(awk '/^roots=\(/{f=1;next} f&&/^\)/{exit} f{print $1}' scripts/check-v1-active-contract.sh)
}
mapfile -t others < <(grep -E '^k8s/(clusters|optional|infrastructure/previews)' scripts/plan/roots.txt)
# Applications ecrites a la main, gardes des previews et dossiers qui declarent les Applications : absents de roots.txt,
# dont le rejeu rend aussi de vieux commits. Couverture verifiee par tests/harness/check-sensitive-roots-test.sh.
declared=(k8s/bootstrap/argocd-root k8s/bootstrap/infra-root k8s/clusters/oracle-a1/argocd-root k8s/optional k8s/optional/lasuite k8s/previews/guardrails)
((${#roots[@]} && ${#others[@]})) || fail "no_root"
mapfile -t roots < <(printf '%s\n' "${roots[@]}" "${others[@]}" "${declared[@]}" | sort -u)

[[ $mode == roots ]] && { printf '%s\n' "${roots[@]}"; exit 0; }

work="$(mktemp -d "${TMPDIR:-/tmp}/sensitive.XXXXXX")"
trap 'rm -rf "$work"' EXIT
bash scripts/lib/render-cache.sh prerender "${roots[@]}" || fail "render_failed"
policies="$(yq eval-all '.metadata.name' "$POLICY" | grep -c '^sensitive-')" || fail "policy_unreadable"

# Une racine : violations de Kyverno, puis empreinte du contenu utile. Une racine a la fois : la CLI refuse deux
# objets de meme nom, frequents entre deux clusters.
scan() {
  local root=$1 file cluster=homelab
  local out="$work/${root//\//__}"
  [[ "$root" == k8s/clusters/oracle-a1/* ]] && cluster=oracle-a1
  file="$(bash scripts/lib/render-cache.sh render "$root")" || return 1
  kyverno apply "$POLICY" --resource "$file" --remove-color >"$out.kyverno" 2>"$out.err" || true
  grep -q "^Applying $policies policy rule" "$out.kyverno" && grep -Eq '^pass: [0-9]+, fail: [0-9]+, warn: [0-9]+, error: 0,' "$out.kyverno" || return 1
  sed -nE 's/^policy ([^ ]+) -> resource ([^ ]+) failed:.*/\2\t\1/p' "$out.kyverno" | sort -u >"$out.found"
  [[ "$(sed -nE 's/^pass: [0-9]+, fail: ([0-9]+),.*/\1/p' "$out.kyverno")" == "$(wc -l <"$out.found" | tr -d ' ')" ]] || return 1
  yq eval -o=json -I=0 'select(.kind != null) | [(.metadata.namespace // "") + "/" + .kind + "/" + .metadata.name,
    {"api": .apiVersion, "rules": .rules, "aggregation": .aggregationRule, "role": .roleRef, "subjects": .subjects, "spec": .spec}]' "$file" >"$out.json" || return 1
  python3 -I - "$cluster" "$out.found" "$out.json" >"$out.tsv" <<'PY'
import hashlib, json, sys
cluster, found, objects = sys.argv[1:]
content = {}
for line in open(objects, encoding="utf-8"):
    key, body = json.loads(line)
    content.setdefault(key, []).append(json.dumps(body, sort_keys=True))
for line in open(found, encoding="utf-8"):
    key, rule = line.rstrip("\n").split("\t")
    digest = hashlib.sha256("\n".join([cluster, rule, key, *content[key]]).encode()).hexdigest()
    print(digest, cluster, rule, key, sep="\t")
PY
}
export -f scan
export POLICY work policies
# xargs sort en erreur si une seule racine echoue.
# shellcheck disable=SC2016
printf '%s\n' "${roots[@]}" | xargs -P 6 -n 1 bash -euo pipefail -c 'scan "$1" || { echo "  scan_failed root=$1" >&2; exit 1; }' _ || fail "scan_failed"
sort -u "$work"/*.tsv >"$work/current"

if [[ $mode == update ]]; then
  {
    echo "# Registre des objets sensibles du rendu (scripts/check-sensitive-objects.sh) : une empreinte par objet et par regle."
    echo "# Chemin reserve : le merge d'une PR qui le change revient a Paul. Regenerer : bash scripts/check-sensitive-objects.sh --update"
    cut -f1 "$work/current" | sort -u
  } >"$REGISTER"
  echo "SENSITIVE_REGISTER=UPDATED objects=$(wc -l <"$work/current" | tr -d ' ')"
  exit 0
fi

[[ -s "$REGISTER" ]] || fail "register_missing"
{ grep -vE '^#|^$' "$REGISTER" || true; } | sort -u >"$work/register"
awk -F'\t' 'FILENAME == ARGV[1] { known[$1]; next } !($1 in known)' "$work/register" "$work/current" >"$work/new"
if [[ -s "$work/new" ]]; then
  echo "SENSITIVE_OBJECTS=FAIL new=$(wc -l <"$work/new" | tr -d ' ')" >&2
  awk -F'\t' '{print "  " $2 " " $3 " -> " $4}' "$work/new" >&2
  echo "Changement reserve a Paul : inscrire l'objet avec bash scripts/check-sensitive-objects.sh --update, et laisser la PR en brouillon." >&2
  exit 1
fi

# Objets inscrits par ce changement : nommes meme quand le controle passe.
if [[ -n "${SENSITIVE_BASE:-}" ]]; then base=$SENSITIVE_BASE
elif [[ -n "${GITHUB_ACTIONS:-}" ]]; then base='HEAD^1'
else base="$(git merge-base origin/main HEAD 2>/dev/null)" || base=HEAD; fi
git rev-parse -q --verify "$base^{commit}" >/dev/null || fail "base_unreadable base=$base"
if [[ -n "$(git ls-tree "$base" -- policy/sensitive.tsv)" ]]; then
  git show "$base:policy/sensitive.tsv" >"$work/base" || fail "base_unreadable base=$base"
  awk -F'\t' 'FILENAME == ARGV[1] { known[$1]; next } !($1 in known) { print $2 " " $3 " -> " $4 }' "$work/base" "$work/current" >"$work/registered"
  if [[ -s "$work/registered" ]]; then
    count="$(wc -l <"$work/registered" | tr -d ' ')"
    echo "SENSITIVE_REGISTERED=$count (inscrits ou modifies depuis la base)"
    sed 's/^/  /' "$work/registered"
    if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
      echo "::warning title=Objets sensibles inscrits ($count)::$(paste -sd '~' "$work/registered" | sed 's/%/%25/g; s/~/%0A/g')"
      # shellcheck disable=SC2016
      [[ -z "${GITHUB_STEP_SUMMARY:-}" ]] || { echo "### Objets sensibles inscrits ($count)"; sed 's/.*/- `&`/' "$work/registered"; } >>"$GITHUB_STEP_SUMMARY"
    fi
  fi
else
  echo "SENSITIVE_REGISTERED=all (registre absent de la base)"
fi
gone=0
[[ $full == true ]] && gone="$(comm -23 "$work/register" <(cut -f1 "$work/current" | sort -u) | wc -l | tr -d ' ')"
echo "SENSITIVE_OBJECTS=PASS objects=$(wc -l <"$work/current" | tr -d ' ') roots=${#roots[@]} gone=$gone"
