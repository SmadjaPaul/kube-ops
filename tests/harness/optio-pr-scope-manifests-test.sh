#!/usr/bin/env bash
# PLT-1064 : scripts/check-sensitive-manifests.sh sur le dépôt, puis sur des dépôts d'essai (une forme par cas).
# Aucune écriture dans le dépôt ; aucun chart distant dans les essais.
set -euo pipefail
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
check="$repo_root/scripts/check-sensitive-manifests.sh"
tmp=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
cases=0
app=k8s/applications/web/demo
# new_repo : dépôt d'essai propre (un ConfigMap libre et un Role sous un chemin réservé).
new_repo() {
  repo="$tmp/repo$cases"
  mkdir -p "$repo/$app" "$repo/k8s/infrastructure/auth/demo"
  git -C "$repo" init -q
  printf 'resources:\n  - config.yaml\n  - ../../../infrastructure/auth/demo\n' >"$repo/$app/kustomization.yaml"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: demo\n' >"$repo/$app/config.yaml"
  printf 'resources:\n  - role.yaml\n' >"$repo/k8s/infrastructure/auth/demo/kustomization.yaml"
  role >"$repo/k8s/infrastructure/auth/demo/role.yaml"
}
role() { printf 'apiVersion: rbac.authorization.k8s.io/v1\nkind: Role\nmetadata:\n  name: %s\nrules: []\n' "${1:-demo}"; }
add_resource() { printf 'resources:\n  - config.yaml\n  - %s\n' "$1" >"$repo/$app/kustomization.yaml"; }
# expect <nom> <motif attendu> [--update] : joue le contrôle sur le dépôt d'essai.
expect() {
  local name=$1 want=$2 out
  shift 2
  git -C "$repo" add -A
  out=$(bash "$check" "$repo" "$@" 2>&1) || true
  grep -F -- "$want" <<<"$out" >/dev/null || { printf 'FAIL case=%s attendu=%s obtenu=%s\n' "$name" "$want" "$out" >&2; exit 1; }
  cases=$((cases + 1))
}
new_repo
expect propre SENSITIVE_MANIFESTS=PASS
new_repo
printf '{"apiVersion": "rbac.authorization.k8s.io/v1",\n "kind":\n  "Role",\n "metadata": {"name": "x"}}\n' >"$repo/$app/extra.json"
expect flux_coupe "not_reserved=$app/extra.json"
new_repo
printf '{"apiVersion": "v1", "kind": "List", "items": [{\n  "apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": "x"}}]}\n' >"$repo/$app/extra.json"
expect items_coupes "not_reserved=$app/extra.json"
for sep in '\r' '\342\200\250' '\302\205'; do
  new_repo
  # shellcheck disable=SC2059 # la séquence est le format
  printf "# note$sep" >"$repo/$app/extra.yaml"
  role >>"$repo/$app/extra.yaml"
  expect "separateur_$cases" line_separator
done
new_repo
{
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n    name: x\n    annotations:\n        a: "un\n deux"\n---\n'
  role
} >"$repo/$app/extra.yaml"
expect chaine_moins_indentee "not_reserved=$app/extra.yaml"
new_repo
role | iconv -f UTF-8 -t UTF-16 >"$repo/$app/extra.yaml"
expect utf16 not_utf8
new_repo
cat >>"$repo/$app/kustomization.yaml" <<'YAML'
patches:
  - target: {kind: ConfigMap, name: demo}
    options: {allowKindChange: true, allowNameChange: true}
    patch: |-
      apiVersion: rbac.authorization.k8s.io/v1
      kind: Role
      metadata:
        name: demo
YAML
expect changement_de_type "not_reserved=$app/config.yaml"
new_repo
role x >"$repo/$app/extra.txt"
add_resource extra.txt
expect extension_non_lue "unread_extension=$app/extra.txt"
new_repo
printf 'a: [\n' >"$repo/$app/extra.yaml"
expect illisible unreadable_manifest
new_repo
add_resource absent.yaml
expect reference_absente render_failed
new_repo
mkdir -p "$repo/$app/charts/local/templates"
printf 'apiVersion: v2\nname: local\nversion: 1.0.0\n' >"$repo/$app/charts/local/Chart.yaml"
role chart >"$repo/$app/charts/local/templates/role.yaml"
printf '{}\n' >"$repo/$app/charts/local/values.yaml"
printf 'helmCharts:\n  - name: local\n    releaseName: local\n' >>"$repo/$app/kustomization.yaml"
expect chart_non_inscrit generated_not_listed=
expect chart_inscription SENSITIVE_MANIFESTS=PASS --update
expect chart_inscrit SENSITIVE_MANIFESTS=PASS
role autre >"$repo/$app/charts/local/templates/autre.yaml"
expect chart_objet_ajoute 'generated_not_listed='"$app/kustomization.yaml Role//autre"
out=$(bash "$check" "$repo_root" 2>&1) || { printf 'FAIL case=depot %s\n' "$out" >&2; exit 1; }
echo "$out"
echo "OPTIO_PR_SCOPE_MANIFESTS_TEST=PASS cases=$((cases + 1))"
