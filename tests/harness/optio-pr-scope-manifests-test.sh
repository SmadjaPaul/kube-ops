#!/usr/bin/env bash
# PLT-1064 : scripts/check-sensitive-manifests.sh sur le dépôt, puis sur des dépôts d'essai (un cas par situation).
# shellcheck disable=SC2016 # textes littéraux : « $patch » et le script de l outil d essai
# Aucune écriture de fichier suivi ; aucun chart distant dans les essais.
set -euo pipefail
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
check="$repo_root/scripts/check-sensitive-manifests.sh"
tmp=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
export MISE_TRUSTED_CONFIG_PATHS="$tmp" RENDER_RETRY_DELAY_SECONDS=0
cases=0
app=k8s/applications/web/demo
auth=k8s/infrastructure/auth/demo

role() { printf 'apiVersion: rbac.authorization.k8s.io/v1\nkind: Role\nmetadata:\n  name: %s\nrules: []\n' "${1:-demo}"; }
kust() { printf 'resources: [%s]\n' "$1" >"$repo/$app/kustomization.yaml"; }
# new_repo : une application qui inclut un Role, déjà inscrit au registre.
new_repo() {
  repo="$tmp/repo$cases"
  mkdir -p "$repo/$app" "$repo/$auth"
  git -C "$repo" init -q
  [ ! -f "$repo_root/mise.toml" ] || cp "$repo_root/mise.toml" "$repo/"
  kust "../../../infrastructure/auth/demo"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: demo\n' >"$repo/$app/config.yaml"
  printf 'resources: [role.yaml]\n' >"$repo/$auth/kustomization.yaml"
  role >"$repo/$auth/role.yaml"
  RENDER_CACHE_DIR="$tmp/cache" bash "$check" "$repo" --update >/dev/null
}
# patch <yaml> : ajoute un patch à l'application.
patch() { printf 'patches:\n%s\n' "$1" >>"$repo/$app/kustomization.yaml"; }
application() { # <chemin déployé>
  mkdir -p "$repo/k8s/bootstrap"
  printf 'apiVersion: argoproj.io/v1alpha1\nkind: Application\nmetadata: {name: demo}\nspec:\n  source: {repoURL: https://github.com/SmadjaPaul/kube-ops.git, path: %s}\n' "$1" >"$repo/k8s/bootstrap/demo.yaml"
}
# expect <nom> <motif attendu> [--update] : joue le contrôle sur le dépôt d'essai.
expect() {
  local name=$1 want=$2 out
  shift 2
  out=$(RENDER_CACHE_DIR="$tmp/cache" bash "$check" "$repo" "$@" 2>&1) || true
  grep -F -- "$want" <<<"$out" >/dev/null || { printf 'FAIL case=%s attendu=%s obtenu=%s\n' "$name" "$want" "$out" >&2; exit 1; }
  cases=$((cases + 1))
}
pass=SENSITIVE_MANIFESTS=PASS
new=not_registered=

new_repo
expect propre "$pass"
patch '  - target: {kind: Role}
    patch: |-
      - {op: add, path: /metadata/labels, value: {helm.sh/chart: demo-2, app.kubernetes.io/version: "2"}}
      - {op: add, path: /metadata/annotations, value: {helm.sh/chart: demo-2}}'
expect metadonnees_volatiles "$pass" --update
expect metadonnees_volatiles_controle "$pass"

for field in labels annotations; do
  new_repo
  patch "  - target: {kind: Role}
    patch: |-
      - {op: add, path: /metadata/$field, value: {rbac.authorization.k8s.io/aggregate-to-admin: 'true'}}"
  expect "metadonnees_$field" "$new"
done

new_repo
patch '  - target: {kind: Role}
    patch: |-
      - {op: add, path: /rules/-, value: {apiGroups: [""], resources: [secrets], verbs: [get]}}'
expect regles_modifiees "$new"
expect commande_absente "scripts/check-sensitive-manifests.sh --update"

new_repo
patch '  - patch: |-
      apiVersion: rbac.authorization.k8s.io/v1
      kind: Role
      metadata:
        name: demo
        annotations: {"config.kubernetes.io/\x6Frigin": "path: role.yaml"}
      rules: [{apiGroups: [""], resources: [secrets], verbs: [get]}]'
expect annotation_ecrite_par_patch "$new"

new_repo
mkdir "$repo/$app/child"
role extra >"$repo/$app/child/extra.yaml"
printf 'resources: [extra.yaml]\n' >"$repo/$app/child/kustomization.yaml"
kust "child"
patch '  - patch: |-
      $patch: delete
      apiVersion: rbac.authorization.k8s.io/v1
      kind: Role
      metadata: {name: extra}'
application "$app/child"
expect enfant_deploye_seul "$new$app/child/Role"

new_repo
mkdir -p "$repo/k8s/plain"
role extra >"$repo/k8s/plain/extra.yaml"
application k8s/plain
expect dossier_sans_kustomization "${new}k8s/plain/Role"

new_repo
cp "$repo/$app/config.yaml" "$repo/$auth/role.yaml"
expect inscription_perimee stale_entry=
expect commande_perimee "scripts/check-sensitive-manifests.sh --update"

# La commande citée par le message d échec, sans argument de dépôt, doit fonctionner telle quelle.
mkdir -p "$repo/scripts/lib"
cp "$check" "$repo/scripts/"
cp "$repo_root/scripts/lib/render-cache.sh" "$repo/scripts/lib/"
out=$(cd "$repo" && RENDER_CACHE_DIR="$tmp/cache" bash scripts/check-sensitive-manifests.sh --update 2>&1) || true
grep -F "$pass" <<<"$out" >/dev/null || { printf "FAIL case=commande_sans_depot obtenu=%s\n" "$out" >&2; exit 1; }
cases=$((cases + 1))
expect commande_sans_depot_controle "$pass"
expect option_inconnue unknown_option=--updat --updat
expect depot_en_trop extra_argument=autre autre

new_repo
printf '{"apiVersion": "rbac.authorization.k8s.io/v1",\n "kind":\n  "Role",\n "metadata": {"name": "x"}}\n' >"$repo/$app/extra.json"
kust extra.json
expect flux_coupe "$new"

new_repo
printf '{"apiVersion": "v1", "kind": "List", "items": [{\n  "apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": "x"}}]}\n' >"$repo/$app/extra.json"
kust extra.json
expect items_coupes "$new"

for sep in '\r' '\342\200\250' '\302\205'; do
  new_repo
  # shellcheck disable=SC2059 # la séquence est le format
  printf "# note$sep" >"$repo/$app/extra.yaml"
  role x >>"$repo/$app/extra.yaml"
  expect "separateur_$cases" line_separator
done

new_repo
{ printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n    name: x\n    annotations:\n        a: "un\n deux"\n---\n'; role x; } >"$repo/$app/extra.yaml"
kust extra.yaml
expect chaine_moins_indentee "$new"

new_repo
role x | iconv -f UTF-8 -t UTF-16 >"$repo/$app/extra.yaml"
expect utf16 not_utf8

new_repo
kust config.yaml
patch '  - target: {kind: ConfigMap, name: demo}
    options: {allowKindChange: true}
    patch: |-
      apiVersion: rbac.authorization.k8s.io/v1
      kind: Role
      metadata: {name: demo}'
expect changement_de_type "$new"

new_repo
role x >"$repo/$app/extra.txt"
kust extra.txt
expect autre_extension "$new"

# Liste d'un type précis, et types de politiques.
new_repo
printf 'apiVersion: rbac.authorization.k8s.io/v1\nkind: RoleList\nitems:\n  - {apiVersion: rbac.authorization.k8s.io/v1, kind: Role, metadata: {name: x}}\n' >"$repo/k8s/list.yaml"
application k8s/raw
mkdir "$repo/k8s/raw"
mv "$repo/k8s/list.yaml" "$repo/k8s/raw/list.yaml"
expect liste_typee "${new}k8s/raw/Role/-/x"

for kind in Policy GeneratingPolicy ImageValidatingPolicy NamespacedGeneratingPolicy NamespacedImageValidatingPolicy NamespacedValidatingPolicy NamespacedMutatingPolicy DeletingPolicy NamespacedDeletingPolicy CleanupPolicy ClusterCleanupPolicy; do
  new_repo
  printf 'apiVersion: policies.kyverno.io/v1\nkind: %s\nmetadata: {name: x}\n' "$kind" >"$repo/$app/extra.yaml"
  kust extra.yaml
  expect "type_$kind" "${new}$app/$kind/-/x"
done

for name in Kustomization KUSTOMIZATION.YAML Kustomization.yml; do
  new_repo
  mkdir "$repo/$app/sub"
  printf 'resources: []\n' >"$repo/$app/sub/$name"
  expect "nom_$name" "kustomization_name=$app/sub/$name"
done

# Deux racines dont le chemin ne diffère que par « / » et « _ ».
new_repo
mkdir -p "$repo/k8s/web/demo" "$repo/k8s/web_demo"
for dir in web/demo web_demo; do
  printf 'resources: [role.yaml]\n' >"$repo/k8s/$dir/kustomization.yaml"
done
role un >"$repo/k8s/web/demo/role.yaml"
role deux >"$repo/k8s/web_demo/role.yaml"
expect racines_homonymes "$pass" --update
for line in 'k8s/web/demo	Role	-	un	' 'k8s/web_demo	Role	-	deux	'; do
  grep -qF -- "$(printf %b "$line")" "$repo/policy/sensitive-objects.tsv" || { echo "FAIL case=racines_homonymes_registre" >&2; exit 1; }
done

new_repo
mkdir "$repo/k8s/raw"
role x >"$repo/k8s/raw/role.yaml"
printf '{}\n' >"$repo/k8s/raw/extra.jsonnet"
application k8s/raw
expect extension_non_lue "unread_file=k8s/raw/extra.jsonnet"

new_repo
kust absent.yaml
expect racine_non_rendable "render_failed=$app"
printf 'exception\t%s\n' "$app" >>"$repo/policy/sensitive-objects.tsv"
expect exception_affichee "SENSITIVE_MANIFESTS_EXCEPTION root=$app"

new_repo
chart="$repo/$app/charts/local"
mkdir -p "$chart/templates"
printf 'apiVersion: v2\nname: local\nversion: 1.0.0\n' >"$chart/Chart.yaml"
printf 'verb: get\n' >"$chart/values.yaml"
printf '{{- /* essai */ -}}\napiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRole\nmetadata: {name: chart}\nrules: [{apiGroups: [""], resources: [pods], verbs: [{{ .Values.verb }}]}]\n' >"$chart/templates/role.yaml"
printf 'helmCharts:\n  - name: local\n    releaseName: local\n' >>"$repo/$app/kustomization.yaml"
expect chart_non_inscrit "$new"
expect chart_inscription "$pass" --update
printf '    valuesInline: {verb: delete}\n' >>"$repo/$app/kustomization.yaml"
expect chart_valeurs_modifiees "$new"

new_repo
mkdir "$tmp/bin"
# Outil d'essai : les deux premiers rendus répondent 503.
printf '#!/bin/sh\n[ "$1" = version ] && exec "%s" version\nn=$(cat "%s/n" 2>/dev/null || echo 0); echo $((n+1)) >"%s/n"\n[ "$n" -ge 2 ] || { echo "503 Service Unavailable" >&2; exit 1; }\nexec "%s" "$@"\n' \
  "$(cd "$repo" && command -v kustomize)" "$tmp" "$tmp" "$(cd "$repo" && command -v kustomize)" >"$tmp/bin/kustomize"
chmod +x "$tmp/bin/kustomize"
kust "../../../infrastructure/auth/demo, config.yaml"
PATH="$tmp/bin:$PATH" expect incident_reseau_rejoue "$pass"

# Outil d'essai : deux échecs d'un motif quelconque, puis le rendu réel.
new_repo
sed -i.bak 's/503 Service Unavailable/Error: chart pull failed/' "$tmp/bin/kustomize"
rm -f "$tmp/n"
kust "../../../infrastructure/auth/demo, config.yaml"
printf '# autre rendu\n' >>"$repo/$app/kustomization.yaml"
PATH="$tmp/bin:$PATH" expect echec_quelconque_rejoue "$pass"

new_repo
long=$(printf 'x%.0s' {1..600})
printf '#!/bin/sh\n[ "$1" = version ] && exec "%s" version\necho "Error: debut-%s-fin" >&2\nexit 1\n' \
  "$(cd "$repo" && command -v kustomize)" "$long" >"$tmp/bin/kustomize"
printf '# echec durable\n' >>"$repo/$app/kustomization.yaml"
PATH="$tmp/bin:$PATH" expect erreur_complete "Error: debut-$long-fin"

new_repo
rm "$repo/$app/kustomization.yaml" "$repo/$auth/kustomization.yaml"
expect aucune_racine no_root
rm -r "$repo/k8s"
expect aucun_manifeste no_manifest

out=$(bash "$check" "$repo_root" 2>&1) || { printf 'FAIL case=depot %s\n' "$out" >&2; exit 1; }
echo "$out"
echo "OPTIO_PR_SCOPE_MANIFESTS_TEST=PASS cases=$((cases + 1))"
