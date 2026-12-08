#!/usr/bin/env bash
# PLT-824 : contrat du portail quotidien (Glance) et de la selection BI.
#   1. Glance est un portail NON sensible : configuration versionnee dans Git, widgets
#      sur liste blanche, aucun widget prive, aucun credential global, aucune injection
#      de secret ; un widget prive exige une preuve d'identite effective.
#   2. Une seule BI, et aucune sans preuve end-to-end d'autorisation
#      (`end_to_end_proof: proven` + OIDC natif de l'app BI).
# Statique : aucun acces cluster, aucun appel reseau, aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

app_dir="k8s/applications/tools/glance"
config_map="$app_dir/configmap.yaml"
qualification="docs/operations/personal-analytics-bi-qualification.md"
allowed_widgets=(bookmarks clock rss search weather)

fail() {
  echo "PERSONAL_ANALYTICS=FAIL $*" >&2
  exit 1
}

# check <message> <expression yq> <fichier> : l'expression doit valoir vrai.
check() {
  yq -e "$2" "$3" >/dev/null 2>&1 || fail "$1"
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/personal-analytics.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# check_glance_config <fichier yaml Glance> : conforme au portail non sensible ?
check_glance_config() {
  local file=$1 types
  # Aucun credential global : pas de section `auth` (un compte partage par tous
  # n'existe pas ; l'identite effective doit venir de l'identity du cluster).
  if yq -e 'has("auth")' "$file" >/dev/null 2>&1; then echo "section auth (credential global) dans $file" >&2; return 1; fi
  # Types de widgets sur liste blanche.
  while IFS= read -r types; do
    [[ -n $types ]] || continue
    [[ " ${allowed_widgets[*]} " == *" $types "* ]] || { echo "type de widget non admis: $types ($file)" >&2; return 1; }
  done < <(yq -r '.. | select(tag == "!!map" and has("type")) | .type' "$file" | sort -u)
  # Aucun widget ni vue prive : la preuve d'identite effective n'est pas etablie.
  # Glance v0.8.8 ignore une cle inconnue, donc `private: true` ne cacherait rien.
  if yq -e '[.. | select(tag == "!!map") | select(has("private"))] | length > 0' "$file" >/dev/null 2>&1; then echo "widget ou vue prive dans $file" >&2; return 1; fi
  # Aucune cle de credential (mot de passe, secret, jeton, cle d'API, bearer).
  if yq -e '[.. | select(tag == "!!map") | keys[] | select(test("(?i)^(password(-hash)?|secret(-key)?|token|api[-_]?key|bearer|credential)$"))] | length > 0' "$file" >/dev/null 2>&1; then echo "cle de credential dans $file" >&2; return 1; fi
  # Aucune injection de secret (`${secret:...}`, `${readFileFromEnv:...}`, `${SECRET}`).
  if yq -r '.. | select(tag == "!!str") | .' "$file" | grep -Eqi 'secret[-_]?key|readFileFromEnv:|\$\{(SECRET|TOKEN|PASSWORD|API_?KEY)'; then echo "injection de credential dans $file" >&2; return 1; fi
  return 0
}

# ------------------------------------------------------------------ 1. portail Glance
for f in namespace.yaml configmap.yaml app.yaml; do
  [[ -f $app_dir/$f ]] || fail "le manifeste Glance est absent ($app_dir/$f)"
done

# La configuration du portail est le contenu du ConfigMap, pas le ConfigMap lui-meme.
check "le ConfigMap Glance ne porte que glance.yml" \
  '(.data | keys | length) == 1 and (.data | has("glance.yml"))' "$config_map"
yq -r '.data["glance.yml"]' "$config_map" >"$tmp/glance.yml"
check_glance_config "$tmp/glance.yml" ||
  fail "la configuration Glance n'est pas conforme au portail non sensible"

# La configuration est montee en lecture seule depuis le ConfigMap.
# app.yaml porte le Deployment, la Service, la HTTPRoute et la CiliumNetworkPolicy :
# chaque controle lit le document concerne (kind), jamais le reste du fichier.
check "le Deployment Glance ne monte pas le ConfigMap glance-config" \
  '[select(.kind == "Deployment").spec.template.spec.volumes[] | select(.configMap.name == "glance-config")] | length == 1' \
  "$app_dir/app.yaml"
check "la configuration Glance n'est pas montee en lecture seule sur /app/config" \
  '[select(.kind == "Deployment").spec.template.spec.containers[].volumeMounts[] | select(.name == "config") | select(.readOnly == true and .mountPath == "/app/config")] | length == 1' \
  "$app_dir/app.yaml"

# La route est interne (LAN) : le portail n'est pas expose sur la gateway external.
check "la route Glance est sur la gateway internal" \
  '([select(.kind == "HTTPRoute")] | length == 1) and ([.spec.parentRefs[] | select(.name == "internal")] | length == 1)' "$app_dir/app.yaml"
check "la route Glance n'est pas sur la gateway external" \
  '([select(.kind == "HTTPRoute")] | length == 1) and ([.spec.parentRefs[] | select(.name == "external")] | length == 0)' "$app_dir/app.yaml"

# La politique Cilium denies par defaut (ingress et egress declares).
check "la CiliumNetworkPolicy Glance ne declare pas ingress et egress" \
  'select(.kind == "CiliumNetworkPolicy") | (.spec.ingress | length) > 0 and (.spec.egress | length) > 0' \
  "$app_dir/app.yaml"

# ------------------------------------------------------------------ 2. selection BI
[[ -f $qualification ]] || fail "le releve de qualification BI est absent ($qualification)"
grep -q '^end_to_end_proof: ' "$qualification" ||
  fail "le releve de qualification ne porte pas le statut end_to_end_proof"

mapfile -t bis < <(find k8s/applications -mindepth 2 -maxdepth 3 -type d \
  \( -name 'superset*' -o -name 'shaper*' -o -name 'cube*' \) | sort)
((${#bis[@]} <= 1)) || fail "plusieurs BI declarees (${bis[*]}) : une seule BI est retenue"

if ((${#bis[@]} == 1)); then
  bi="${bis[0]}"
  grep -qx 'end_to_end_proof: proven' "$qualification" ||
    fail "BI $bi presente sans preuve end-to-end d'autorisation dans $qualification"
  yq -e '.auth == "oidc"' "$bi/app-test.yaml" >/dev/null 2>&1 ||
    fail "BI $bi sans OIDC natif declare : l'identite lecteur ne serait pas propagee"
fi

# ------------------------------------------------------------------ 3. fixtures negatives
# Le contrat doit refuser lui-meme ce qu'il refuse dans le depot.
negatives=(
  'widget prive|pages: [{columns: [{widgets: [{type: bookmarks, private: true}]}]}]'
  'credential global|auth: {secret-key: k, users: {everyone: {password: p}}}'
  'widget sensible|pages: [{columns: [{widgets: [{type: server-stats}]}]}]'
  'injection de secret|pages: [{columns: [{widgets: [{type: rss, feeds: [{url: "${SECRET_RSS_URL}"}]}]}]}]'
)
for negative in "${negatives[@]}"; do
  printf '%s\n' "${negative#*|}" >"$tmp/negative.yml"
  if check_glance_config "$tmp/negative.yml" 2>/dev/null; then
    fail "la fixture negative (${negative%%|*}) n'a pas ete refusee"
  fi
done

echo "PERSONAL_ANALYTICS=PASS widgets=${#allowed_widgets[@]} bi=${#bis[@]}"
