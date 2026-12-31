#!/usr/bin/env bash
# PRD-204 : registre secret-free des jetons du chantier Maison.
#
# Le registre (docs/operations/maison-token-registry.md) recense chaque jeton du
# chantier : echeance declaree, regle de duree, echeance relue, renouvellement.
#
# Refus : entree incomplete ; date relue sans date de relecture ; valeur de
# secret ; echeance contredite par la regle d'alerte ; credential ou cle absent
# du registre ; cablage cite absent ; perimetre qui derive ; runbook sans renvoi.
# Statique : aucun reseau, aucune ecriture dans le depot, aucun port fixe.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
registry_rel="docs/operations/maison-token-registry.md"
rule_rel="k8s/infrastructure/monitoring/prometheus-stack/home-assistant-token-rules.yaml"
runbook_rel="docs/operations/alert-runbooks.md"

# Arbres du chantier explorés par le contrat ("*" = tous les documents).
readonly MAISON_SCOPE=(
  "k8s/applications/automation/hassio|*"
  "k8s/applications/automation/music-assistant|*"
  "k8s/applications/media/polyfin|*"
  "k8s/applications/platform/mcp-gateway|mcp-gateway-ha*"
  "k8s/infrastructure/auth/authentik/extra|authentik-blueprint-polyfin*"
)

# Colonnes du registre, dans l'ordre : une entree les porte toutes.
readonly COLUMNS=(
  "Entrée" "Propriétaire" "Emplacement logique" "Échéance déclarée"
  "Règle d'échéance" "Échéance relue" "Relecture le" "Source de la relecture"
  "Renouvellement" "Preuve"
)

# Pas des jetons : client public ; R2 et CNPG ont un autre cycle de vie.
readonly EXCLUDED_IDENTIFIERS=(
  "APP_HASSIO_OAUTH_CLIENT_ID" "R2_CNPG_WRITER_ACCESS_KEY_ID"
  "R2_CNPG_WRITER_SECRET_ACCESS_KEY" "R2_S3_ENDPOINT"
  "polyfin-cnpg-r2-credentials" "polyfin-db-app"
)

# Mots usuels d'un mot de passe : le contrat refuse leur concatenation.
readonly MOTS_USUELS='changeme|qwerty|azerty|azertyuiop|qwertyuiop|letmein|welcome|iloveyou|passw0rd|password|motdepasse|admin|secret|soleil|dragon|monkey|shadow|master|football|baseball|superman|batman|bonjour'

# Formes de credential declarees par un manifest : cle Doppler, cle de Secret, Secret cible, monte, projete, reference, tire.
readonly YQ_IDENTIFIERS='(.spec.data[]?.remoteRef.key, (. as $doc | .spec.data[]? | (($doc.spec.target.name? // $doc.metadata.name? // "") + "::" + (.secretKey? // ""))), (. as $doc | (($doc.spec.target.template.data // {}) | keys)[] | (($doc.spec.target.name? // $doc.metadata.name? // "") + "::" + .)), .spec.target.name? // "", .spec.dataFrom[]?.extract.key? // "", (.. | select(tag == "!!map") | select(has("secretName") and has("items")) | .secretName + "::" + .items[].key), (.. | select(tag == "!!map") | select(has("secret")) | .secret | select(tag == "!!map") | select(has("name") and has("items")) | .name + "::" + .items[].key), (.. | select(tag == "!!map") | select(has("name") and has("key")) | .name + "::" + .key), (.. | select(tag == "!!map") | to_entries[] | select(.key | tag == "!!str") | select(.key | test("(?i)secret")) | select(.key != "secretStoreRef" and .key != "secretKey") | .value | (select(tag == "!!str"), (select(tag == "!!map") | .name // ""), (select(tag == "!!seq") | .[] | select(tag == "!!map") | .name // "")) | select(test("^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$"))))'

tmp="$(mktemp -d "${TMPDIR:-/tmp}/maison-token-registry.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "MAISON_TOKEN_REGISTRY=FAIL $*" >&2; exit 1; }

for tool in yq awk sed date; do
  command -v "$tool" >/dev/null || fail "reason=tool_missing tool=$tool"
done

add() { out+="$1"$'\n'; }

cells() {
  printf '%s\n' "$1" | awk -F'|' '{for (i = 2; i < NF; i++) { c = $i; gsub(/^[ \t]+|[ \t]+$/, "", c); print c }}'
}

table_lines() { awk '/^## /{t=($0 ~ /^## Registre/)?1:0;next} t && /^ *\|/{print}' "$1"; }

table_rows() { table_lines "$1" | grep -vE '^ *\|[ \t]*:?-{2,}' | tail -n +2; }

glob_to_re() { local g="${1//./\\.}"; printf '^%s$' "${g//\*/.*}"; }

# scope_rows <registre> : "arbre|motif" du perimetre declare par le registre.
scope_rows() {
  awk '/^## /{sect=($0 ~ /collecte/)?1:0;next} sect && /^- /{print}' "$1" |
    sed -e 's/^- //' -e 's/`//g' -e 's/ *: */|/' -e 's/ *$//'
}

# maison_identifiers <base> [perimetres...] : credential declares par le perimetre.
maison_identifiers() {
  local base="$1" scope tree pattern sel path
  shift
  for scope in "${MAISON_SCOPE[@]}" "$@"; do
    tree="${scope%%|*}"
    pattern="${scope#*|}"
    if [[ "$tree" = /* ]]; then path="$tree"; else path="$base/$tree"; fi
    [[ -d "$path" ]] || { echo "arbre-introuvable=$tree"; continue; }
    sel="select((.metadata.name // \"\") | test(\"$(glob_to_re "$pattern")\")) | "
    find "$path" -type f \( -name '*.yaml' -o -name '*.yml' \) -print0 |
      xargs -0 -r yq eval -r "$sel$YQ_IDENTIFIERS" |
      grep -v '^---$' | grep -v '^$' || echo "collecte-vide-ou-illisible=$tree"
  done | LC_ALL=C sort -u
}

# registry_problems <registre> <regle> <base> [perimetres...] : raisons du refus, une par ligne.
registry_problems() {
  local registry="$1" rule="$2" base="$3"
  shift 3
  local out="" declared expected header rows ids id key epoch rule_date registry_date

  # 1. Perimetre : le registre declare le perimetre que le contrat explore.
  declared="$(scope_rows "$registry" | LC_ALL=C sort)"
  expected="$(printf '%s\n' "${MAISON_SCOPE[@]}" | LC_ALL=C sort)"
  [[ "$declared" == "$expected" ]] ||
    add "le perimetre de collecte declare par le registre differe de celui du contrat"

  for id in "${EXCLUDED_IDENTIFIERS[@]}"; do grep -qF "\`$id\`" <(sed -n '/^## Ce que le registre ne porte pas/,/^## P/p' "$registry") || add "exclusion non declaree par le registre : $id"; done
  # 2. En-tete : les colonnes, dans l'ordre.
  header="$(table_lines "$registry" | head -1)"
  [[ "$(cells "$header")" == "$(printf '%s\n' "${COLUMNS[@]}")" ]] ||
    add "entete de tableau inattendu"
  # 3. Lignes : une entree complete, des dates lisibles, une relecture declaree.
  out+="$(table_rows "$registry" | awk -F'|' -v usuels="$MOTS_USUELS" -f "$tmp/rows.awk")"
  # 4. Couverture : chaque credential a une ligne qui nomme le Secret et la cle.
  ids="$(maison_identifiers "$base" "$@")"
  rows="$(table_rows "$registry")"
  for id in $ids; do
    name="${id%%::*}"; cle="${id##*::}"; [[ "$id" == *"::"* ]] || cle=""
    [[ " ${EXCLUDED_IDENTIFIERS[*]} " == *" $name "* ]] && continue
    grep -qF -- "$name" <<<"$rows" || add "identifiant absent du registre : $name"
    [[ -z "$cle" ]] || { grep -qF -- "$cle" <(grep -F -- "$name" <<<"$rows") || add "cle de secret absente du registre : $name/$cle"; }
  done
  # 5. Exactitude : le cablage cite par le registre existe dans les manifestes.
  pairs="$(awk '{ n = split($0, tok, "`"); for (i = 2; i <= n; i += 2) if (tok[i] ~ /::/) print tok[i] }' <<<"$rows" | LC_ALL=C sort -u)"
  for pair in $pairs; do
    grep -qxF -- "$pair" <<<"$ids" || add "cableage cite absent des manifestes : $pair"
  done
  while IFS= read -r row; do
    for key in $(grep -oE 'clé `[^`]+`' <<<"$row" | cut -d'`' -f2); do
      awk -F'::' -v k="$key" -v row="$row" '(NF == 1 && $0 == k) || (NF == 2 && $2 == k && index(row, "`" $1 "`")) {f=1} END {exit !f}' <<<"$ids" || add "cle non declaree pour le secret de la ligne : $key"
    done
  done <<<"$rows"
  while IFS= read -r key; do
    [[ -z "$key" ]] && continue
    [[ " ${EXCLUDED_IDENTIFIERS[*]} " == *" $key "* ]] && continue
    grep -qxF -- "$key" <<<"$(sed 's/.*:://' <<<"$ids")" && continue
    add "cle citee par le registre que les manifestes ne declarent pas : $key"
  done < <(grep -oE '\b[A-Z][A-Z0-9]*(_[A-Z0-9]+)+\b' "$registry" | LC_ALL=C sort -u)
  # 6. L'echeance declaree du jeton `reconciler` est celle que la regle arme.
  epoch="$(grep -oE 'vector\([0-9]+ - time\(\)\)' "$rule" | grep -oE '[0-9]+' | head -1)"
  if [[ -z "$epoch" ]]; then
    add "la regle d'alerte ne porte pas d'echeance chiffree"
  else
    rule_date="$(date -u -d "@$epoch" +%F 2>/dev/null || date -u -r "$epoch" +%F 2>/dev/null || echo '')"
    registry_date="$(awk -F'|' '$2 ~ /reconciler/ { c = $5; gsub(/^[ \t]+|[ \t]+$/, "", c); print c }' "$registry")"
    [[ "$registry_date" != "$rule_date" ]] &&
      add "echeance declaree du jeton reconciler ($registry_date) differte de la regle d'alerte ($rule_date)"
    [[ -n "$rule_date" ]] && ! grep -qF "expires on $rule_date" "$rule" &&
      add "la description de la regle d'alerte ne porte pas la date $rule_date"
  fi
  # 7. Le runbook de l'alerte renvoie vers le registre du depot.
  if ! grep -qF "maison-token-registry.md" "$repo_root/$runbook_rel"; then
    add "le runbook de l'alerte ne renvoie pas vers le registre"
  fi
  # 8. Aucune valeur : les materiaux de secret connus sont refuses, partout.
  if grep -Eq -- '-----BEGIN [A-Z ]*PRIVATE KEY-----|(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.|xox[baprs]-[A-Za-z0-9-]{10,}' "$registry"; then
    add "le registre porte une valeur qui ressemble a un secret"
  fi
  # 9. La limite de la detection est ecrite : le filet reel est gitleaks.
  grep -qF "gitleaks" "$registry" ||
    add "le registre ne nomme pas gitleaks, filet reel de la detection"

  printf '%s' "$out"
}

# --- lignes et valeurs : le mode « valeur » teste une chaine seule.
cat >"$tmp/rows.awk" <<'ROWS_AWK'
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function iso(s) { return s ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ }
function duree(s) { return s ~ /^[0-9]+ (j|an|mois)( |$)/ }

function mot(s,   np, parts, i, p) {
  np = split(s, parts, /[^A-Za-z0-9]+/)
  for (i = 1; i <= np; i++) { p = parts[i]; if (length(p) >= 4 && p ~ /^[a-z]+$/) return 1 }
  return 0
}

function valeur(s,   n, u) {
  gsub(/`/, "", s); s = trim(s); gsub(/^[),;:!?]+/, "", s); gsub(/[),;:!?]+$/, "", s)
  n = length(s)
  u = s; gsub(/[^A-Za-z0-9]/, "", u); u = tolower(u)
  if (n >= 8 && s !~ /[.\/]/ && s ~ /[A-Z]/ && s ~ /[a-z]/ && s ~ /[0-9]/) return 1
  if (n >= 8 && u ~ ("^(" usuels ")+[0-9]*$")) return 1
  if (n >= 10 && s ~ /[0-9]/ && u ~ ("^(" usuels ")")) return 1
  if (n < 16) return 0
  if (s ~ /^[A-Z0-9]+(_[A-Z0-9]+)+$/) return 0
  if (n >= 24 && s ~ /^[0-9a-fA-F-]+$/ && s ~ /[a-fA-F]/) return 1
  if (s ~ /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/) return 1
  if (s ~ /^[a-z0-9]+([_-][a-z0-9]+)+$/) return 0
  if (mot(s)) return 0
  return (n >= 20)
}

mode == "valeur" { if (valeur($0)) print "valeur"; next }

{
  n = NF - 2
  if (n != 10) { print "ligne " NR " : " n " colonnes, 10 attendues"; next }
  for (i = 2; i < NF; i++) c[i-1] = trim($i)
  for (i = 1; i <= 10; i++) if (c[i] == "") print "ligne " NR " : cellule " i " vide"
  if (!iso(c[4]) && c[4] != "aucune") print "ligne " NR " : echeance declaree illisible (" c[4] ")"
  if (c[5] != "aucune" && !duree(c[5])) print "ligne " NR " : regle d'echeance illisible (" c[5] ")"
  if (iso(c[4]) && duree(c[5])) print "ligne " NR " : echeance declaree et regle d'echeance ne peuvent pas porter deux natures"
  if (!iso(c[6]) && c[6] != "non relue") print "ligne " NR " : echeance relue illisible (" c[6] ")"
  if (!iso(c[7]) && c[7] != "non relue") print "ligne " NR " : date de relecture illisible (" c[7] ")"
  if (iso(c[6]) != iso(c[7])) print "ligne " NR " : echeance relue et date de relecture doivent aller ensemble"
  for (i = 1; i <= 10; i++) {
    m = split(c[i], tok, " ")
    for (t = 1; t <= m; t++) if (valeur(tok[t])) print "ligne " NR " : cellule " i " porte une valeur qui ressemble a un secret"
  }
}
ROWS_AWK

registry="$repo_root/$registry_rel"
rule="$repo_root/$rule_rel"
[[ -f "$registry" ]] || fail "registre absent : $registry_rel"
[[ -f "$rule" ]] || fail "regle d'alerte absente : $rule_rel"

problems="$(registry_problems "$registry" "$rule" "$repo_root")"
if [[ -n "$problems" ]]; then printf '%s\n' "$problems" >&2; fail "le registre ne respecte pas le contrat"; fi

# --- fixtures negatives : chaque cas nomme, une raison attendue.
for fixture in \
  's#| Paul (instance Home Assistant) |#|  |#@@cellule 2 vide' \
  's#| kube-ops (CronJob de rotation) |#| Xk7Qm2Zp9Rt4Vw6Ny8Bc3Df5Gh1J |#@@porte une valeur qui ressemble a un secret' \
  's#| 2027-02-21 |#| 2028-02-21 |#@@differte de la regle' \
  's#| PRD-137 ;#| `APP_FAKE_DECLAREE_KEY` ; PRD-137 ;#@@que les manifestes ne declarent pas' \
  's#`ha-mcp-token::token`#`fake-secret::fake-key`#@@cableage cite absent des manifestes' \
  's#`mcp-gateway-ha\*`#`mcp-gateway-*`#@@differe de celui du contrat' \
  's#`ha-mcp-token::token`#`fake-secret::APP_FAKE_PAIRED_KEY`#@@ne declarent pas : APP_FAKE_PAIRED_KEY' \
  's#`polyfin-db-app`#polyfin-db-app#@@exclusion non declaree par le registre : polyfin-db-app' \
  's#clé `token`), recopié#clé `jeton-absent`), recopié#@@cle non declaree pour le secret de la ligne : jeton-absent' \
  's#| PRD-137 ;#| `fake-secret::absent` ; PRD-137 ;#@@cableage cite absent des manifestes : fake-secret::absent'; do
  expression="${fixture%%@@*}"
  expected="${fixture#*@@}"
  sed "$expression" "$registry" >"$tmp/fixture.md"
  out="$(registry_problems "$tmp/fixture.md" "$rule" "$repo_root")"
  [[ -n "$out" ]] || fail "self-test : la fixture $expression a ete acceptee"
  grep -qF -- "$expected" <<<"$out" ||
    fail "self-test : la fixture $expression n'a pas produit la raison attendue ($expected) : $out"
done

# Un workload sans remoteRef : Secret monte, Secret reference et cle lus sont signales.
mkdir -p "$tmp/extra/k8s/applications/platform/mcp-gateway"
cat >"$tmp/extra/k8s/applications/platform/mcp-gateway/external-secrets.yaml" <<'YAML'
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: mcp-gateway-ha-test}
spec:
  target: {name: mcp-gateway-ha-test}
  data: [{remoteRef: {key: APP_FAKE_HA_TOKEN}}]
  dataFrom: [{extract: {key: APP_FAKE_FROM_KEY}}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: mcp-gateway-ha-test}
spec:
  template:
    spec:
      volumes: [{name: config, secret: {secretName: fake-mounted-secret}}, {name: proj, projected: {sources: [{secret: {name: fake-projected-secret, items: [{key: fake-proj-key}]}}]}}, {name: keys, secret: {secretName: fake-items-secret, items: [{key: fake-item-key}]}}, {name: csi, csi: {nodePublishSecretRef: {name: fake-csi-secret}}}]
      imagePullSecrets: [{name: fake-pull-secret}]
      superuserSecret: {name: fake-super-secret}
      existingSecret: fake-existing-secret
      privateKeySecretRef: {name: fake-acme-secret}
      secretGenerator: [{name: fake-generated-secret}]
      accessKeyId: {name: fake-selector-secret, key: fake-selector-key}
      containers: [{name: app, env: [{valueFrom: {secretKeyRef: {name: fake-env-secret, key: fake-key}}}], envFrom: [{secretRef: {name: fake-envfrom-secret}}]}]
YAML
out="$(registry_problems "$registry" "$rule" "$repo_root" \
  "$tmp/extra/k8s/applications/platform/mcp-gateway|mcp-gateway-ha*")"
for attendu in APP_FAKE_HA_TOKEN APP_FAKE_FROM_KEY fake-mounted-secret fake-env-secret fake-envfrom-secret fake-pull-secret fake-projected-secret fake-csi-secret fake-items-secret fake-super-secret fake-selector-secret fake-existing-secret fake-acme-secret fake-generated-secret; do
  grep -qF -- "identifiant absent du registre : $attendu" <<<"$out" || fail "self-test : $attendu n'a pas ete signale : $out"
done
for id in fake-env-secret/fake-key fake-items-secret/fake-item-key fake-projected-secret/fake-proj-key fake-selector-secret/fake-selector-key; do
  grep -qF -- "cle de secret absente du registre : $id" <<<"$out" || fail "self-test : la cle $id n'a pas ete signalee : $out"
done

# Un arbre absent ou un YAML illisible ne reduit pas le perimetre en silence.
mkdir -p "$tmp/casse" && echo 'a: [' >"$tmp/casse/x.yaml"
out="$(registry_problems "$registry" "$rule" "$repo_root" "$tmp/casse|*" "$tmp/absent|*" 2>/dev/null)"
[[ "$out" == *"collecte-vide-ou-illisible=$tmp/casse"* && "$out" == *"arbre-introuvable=$tmp/absent"* ]] || fail "self-test : perimetre reduit accepte : $out"

# Un nom cite dans la prose du registre ne vaut pas une ligne du registre.
sed 's#^Aucune valeur#Aucune valeur fake-mounted-secret#' "$registry" >"$tmp/prose.md"
out="$(registry_problems "$tmp/prose.md" "$rule" "$repo_root" \
  "$tmp/extra/k8s/applications/platform/mcp-gateway|mcp-gateway-ha*")"
grep -qF -- "identifiant absent du registre : fake-mounted-secret" <<<"$out" ||
  fail "self-test : un nom cite en prose ne vaut pas une ligne du registre : $out"

# Une seconde table ne change pas les entrees du registre.
{ cat "$registry"; printf '\n| Autre | Table |\n| --- | --- |\n| x | y |\n'; } >"$tmp/deux.md"
[[ "$(table_rows "$tmp/deux.md" | wc -l)" -eq 12 ]] || fail "self-test : une seconde table change les entrees du registre"

# --- fixtures de valeur : la heuristique du registre, pas gitleaks (le filet).
refuses=("a3f9c2b1d4e5f60718293a4b5c6d7e8f" "x7f3k9m2p/q4w8z1n5v6c0b3h7" "aBcD-1234-eFgH-5678-XyZa" "abcd1234efgh5678ijkl" "3f8a1b2c-4d5e-6f70-8192-a3b4c5d6e7f" "Passw0rd" "changeme" "password123" "motdepasse2024" "soleilsoleil" "soleil8f3k9m2p" "azertyuiop")
for i in "${!refuses[@]}"; do
  out="$(printf '%s\n' "${refuses[$i]}" | awk -f "$tmp/rows.awk" -v mode=valeur -v usuels="$MOTS_USUELS")"
  [[ -n "$out" ]] || fail "self-test : la fixture de valeur #$i n'a pas ete refusee"
done

echo "MAISON_TOKEN_REGISTRY=PASS entries=$(table_rows "$registry" | wc -l | tr -d ' ')"
