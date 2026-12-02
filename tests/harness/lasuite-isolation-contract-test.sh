#!/usr/bin/env bash
# PRD-148 : cloisonnement multi-utilisateur de l'espace La Suite (Docs, Drive,
# Office). Les manifests doivent couvrir, sans deploiement de production :
#   - OIDC Authentik multi-utilisateur (une identite stable par personne) ;
#   - refus inter-user (acces et invitations des API externes) ;
#   - routes privees (Gateway interne seule) ;
#   - protection des endpoints admin (console admin, adminws, metriques) ;
#   - NetworkPolicies Cilium (default deny puis flux declares) ;
#   - limites CPU/RAM/stockage.
# Niveau de preuve : STATIC. Aucun cluster n'est appele.
set -euo pipefail
# Les chemins de valeurs contiennent [ ] : pas de globbing.
set -f

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/k8s/optional/lasuite"
apps="$root/apps.yaml"
authentik="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/k8s/infrastructure/auth/authentik/extra"
fail() {
  echo "LASUITE_ISOLATION=FAIL: $*" >&2
  exit 1
}
command -v yq >/dev/null || fail "yq (v4) requis"
# Valeur YAML presente : la sortie de yq ne contient ni "null" ni le
# separateur de document.
val() {
  yq -r "$1" "$2" | grep -v -e '^null$' -e '^---$' | head -1 || true
}

# ---------------------------------------------------------------- OIDC Authentik
# Une personne = une identite stable (sub hashe) et un acces par groupe.
# Un secret par client, jamais en clair dans Git.
for app in docs drive; do
  bp="$authentik/blueprints/apps-lasuite-$app.yaml"
  [ -f "$bp" ] || fail "blueprint $app absent"
  grep -Fq 'sub_mode: hashed_user_id' "$bp" || fail "$app : sub_mode hashed_user_id (identite stable par personne)"
  grep -Fq 'client_type: confidential' "$bp" || fail "$app : client confidentiel"
  grep -Fq 'grant_types: [authorization_code]' "$bp" || fail "$app : authorization_code"
  grep -Fq 'policy_engine_mode: any' "$bp" || fail "$app : politique d'acces par groupe"
  grep -Fq 'group: !Find [authentik_core.group, [name, "family"]]' "$bp" || fail "$app : acces limite a family"
  grep -Fq 'group: !Find [authentik_core.group, [name, "authentik-admins"]]' "$bp" || fail "$app : acces authentik-admins"
  grep -Fq 'client_secret: !Env ' "$bp" || fail "$app : secret du client depuis l'environnement"
  [ "$(grep -c 'client_secret:' "$bp")" = 1 ] || fail "$app : un seul client_secret"
  grep -Fq 'matching_mode: strict' "$bp" || fail "$app : redirect URI strict"
  if grep -Eq 'url: .*\*' "$bp"; then fail "$app : redirect URI joker"; fi
  # Cote La Suite, les endpoints OIDC pointent la meme application Authentik (JWKS, fin de session).
  # PRD-52 : le blueprint est reellement importe (liste du ConfigMap, Secret optionnel injecte).
  grep -Eq "^[[:space:]]*-[[:space:]]*\./blueprints/apps-lasuite-$app\.yaml" "$authentik/kustomization.yml" || fail "$app : blueprint absent du ConfigMap authentik-blueprints"
  # PRD-155 : le secret client nait dans le cluster (source T3), plus de Doppler.
  grep -Fq "name: oidc-lasuite--$app" "$authentik/lasuite-oidc-externalsecret.yaml" || fail "$app : source du secret client OIDC absente"
  grep -Fq "name: oidc-lasuite--$app" "$authentik/../values.yaml" || fail "$app : Secret du client non injecte dans Authentik"
  src_props="$(yq -r ea "select(.kind == \"ExternalSecret\" and .metadata.name == \"oidc-lasuite--$app\") | [.spec.refreshPolicy, .spec.target.creationPolicy] | @csv" "$authentik/lasuite-oidc-externalsecret.yaml" | grep -v -e '^---$' -e '^null$' | head -1)"
  [ "$src_props" = "CreatedOnce,Orphan" ] || fail "$app : source OIDC (CreatedOnce,Orphan attendue) : $src_props"
  grep -Fq "application	lasuite-$app" "$authentik/authentik-objects.inventory.tsv" || fail "$app : application absente de l'inventaire Authentik"
  [ "$(grep -c "application/o/lasuite-$app/" "$apps")" = 2 ] || fail "$app : endpoints OIDC de l'application Authentik lasuite-$app"
done

# PRD-52 : comptes de test e2e dans family, actifs, sans mot de passe dans Git (valeur lue de l'environnement).
e2e="$authentik/blueprints/qa-e2e-user.yaml"
for u in e2e-user e2e-user-secondary; do
  blk=$(awk -v u="$u" '$0 ~ "id: "u"$" {f=1; next} f && /^  - id:/ {exit} f' "$e2e")
  [ -n "$blk" ] || fail "compte $u absent de qa-e2e-user.yaml"
  printf '%s\n' "$blk" | grep -Fq 'is_active: true' || fail "$u : compte actif requis"
  printf '%s\n' "$blk" | grep -Fq 'name, "family"' || fail "$u : groupe family requis"
  printf '%s\n' "$blk" | grep -Eq 'password: !Env ' || fail "$u : mot de passe depuis l'environnement uniquement"
done

# PRD-155 : mots de passe e2e nes dans le cluster (source T3), copie montee par le runner ARC.
e2e_src="oidc-arc-runners-kube-ops-pr--e2e"
grep -Fq "name: $e2e_src" "$authentik/secrets.yml" || fail "source e2e absente de la carte des secrets"
grep -Fq "name: $e2e_src" "$authentik/../values.yaml" || fail "Secret e2e non injecte dans Authentik"
for k in E2E_USER_PASSWORD E2E_SECOND_USER_PASSWORD; do grep -Fq "$k" "$authentik/secrets.yml" || fail "cle $k absente de la source e2e"; done
if grep -Eq 'APP_E2E_(USER|SECOND_USER)_PASSWORD' "$authentik/secrets.yml"; then fail "mots de passe e2e encore lus dans doppler-cluster"; fi
arc="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/k8s/optional/github-actions-arc-kube-ops-pr"
grep -Fq "name: lasuite-arc-e2e" "$arc/e2e-secret.yaml" || fail "copie e2e absente du namespace des runners"
grep -Fq "secretName: lasuite-arc-e2e" "$arc/runner-application.yaml" || fail "le runner ARC ne monte pas la copie e2e"
wf="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/.github/workflows/lasuite-wopi.yaml"
if grep -Eq 'secrets\.(E2E_PASSWORD|E2E_USER_B_PASSWORD)' "$wf"; then fail "le workflow lit encore les mots de passe e2e dans les secrets GitHub"; fi
grep -Fq '/e2e-credentials/E2E_USER_PASSWORD' "$wf" || fail "le workflow ne lit pas le mot de passe e2e depuis le volume"

# --------------------------------------------------------------- refus inter-user
[ "$(grep -c 'OIDC_CREATE_USER: "true"' "$apps")" = 2 ] || fail "OIDC_CREATE_USER : un compte local par personne, sur chaque application"
grep -Fq '"document_access":{"enabled":false' "$apps" || fail "Docs : acces d'un tiers aux documents refuse"
grep -Fq '"document_invitation":{"enabled":false' "$apps" || fail "Docs : invitation d'un tiers refusee"
grep -Fq '"item_access":{"enabled":false' "$apps" || fail "Drive : acces d'un tiers aux items refuse"
grep -Fq '"item_invitation":{"enabled":false' "$apps" || fail "Drive : invitation d'un tiers refusee"
grep -Fq '"users":{"enabled":true,"actions":["get_me"]' "$apps" || fail "API users : get_me seul"
grep -Fq 'INVITATION_VALIDITY_DURATION: "3600"' "$apps" || fail "invitation valable une heure"

# ------------------------------------------------------- routes privees, admin
for f in "$root/routes.yaml" "$root/office-route.yaml"; do
  parents=$(yq -r '.spec.parentRefs[] | (.namespace // "") + "/" + .name' "$f" | grep -v -e '^---$' -e '^null$' | sort -u | tr '\n' ' ')
  [ "$parents" = "gateway/internal " ] || fail "$f : Gateway interne seule (vu : $parents)"
done
office="$root/office-route.yaml"
grep -Fq 'lasuite-deny' "$office" || fail "route office : chemins admin vers le service de refus"
grep -Fq '/cool/adminws/' "$office" || fail "route office : websocket d'administration refuse"
grep -Fq '/cool/getMetrics' "$office" || fail "route office : metriques refusees"
grep -Fq '/browser/dist/admin/' "$office" || fail "route office : console d'administration refusee"
if grep -Eq 'value: /$' "$office"; then fail "route office : pas de catch-all"; fi
grep -Fq 'value: /hosting/' "$office" || fail "route office : decouverte WOPI routee"
grep -Fq 'value: /browser/' "$office" || fail "route office : edition routee"
# Le service de refus n'a aucun endpoint : la Gateway repond 503, Collabora
# n'est jamais sollicite sur les chemins d'administration.
deny=$(val 'select(.kind == "Service" and .metadata.name == "lasuite-deny") | .spec.selector' "$office")
[ -z "$deny" ] || fail "route office : le service de refus a des endpoints"
# Seuls les chemins WOPI atteignent Collabora, les chemins d'administration sont
# refuses par une regle placee avant eux.
allowed=$(yq -r ea '[.spec.rules[] | select(.backendRefs[0].name == "personal-office") | .matches[].path.value] | .[]' "$office" | grep -v -e '^null$' -e '^---$' | sort -u | tr '\n' ' ')
[ "$allowed" = "/browser/ /cool/ /hosting/ " ] || fail "route office : chemins servis par Collabora : $allowed"
refused=$(yq -r ea '[.spec.rules[] | select(.backendRefs[0].name == "lasuite-deny") | .matches[].path.value] | .[]' "$office" | grep -v -e '^null$' -e '^---$' | sort -u | tr '\n' ' ')
[ "$refused" = "/browser/dist/admin/ /cool/adminws/ /cool/getMetrics " ] || fail "route office : chemins refuses : $refused"
first=$(yq -r ea '[.spec.rules[] | .backendRefs[0].name] | .[0]' "$office" | grep -v -e '^null$' -e '^---$' | head -1)
[ "$first" = "lasuite-deny" ] || fail "route office : la regle de refus doit passer avant les chemins WOPI"

# ------------------------------------------------------------------ NetworkPolicy
netpol="$root/networkpolicy.yaml"
[ -f "$netpol" ] || fail "networkpolicy.yaml absent"
if grep -Fq 'kind: NetworkPolicy' "$netpol"; then fail "jamais de NetworkPolicy standard"; fi
grep -Fq 'kind: CiliumNetworkPolicy' "$netpol" || fail "CiliumNetworkPolicy v2"
grep -Fq 'name: lasuite-default-deny' "$netpol" || fail "default deny du namespace absent"
# Une regle vide est un allow-all Cilium ("- {}") : elle annule le refus par defaut.
[ "$(yq -r ea '[.spec.ingress[]?, .spec.egress[]?] | map(select(length == 0)) | length' "$netpol" | awk '{s+=$1} END {print s+0}')" = 0 ] || fail "regle de politique vide (- {}) : allow-all Cilium"
# Chaque politique declare ses deux directions ; le default deny refuse l'entree.
sansEgress=$(yq -r ea 'select(.kind == "CiliumNetworkPolicy") | select(((.spec.egress // []) | length) == 0) | .metadata.name' "$netpol" | grep -v -e '^null$' -e '^---$' || true)
[ -z "$sansEgress" ] || fail "politique sans section egress : $sansEgress"
[ "$(val 'select(.metadata.name == "lasuite-default-deny") | .spec.enableDefaultDeny.ingress' "$netpol")" = "true" ] || fail "default deny du namespace : refus d'entree absent"
if grep -Eq 'toEntities: *\[world\]|toCIDR: ' "$netpol"; then fail "egress vers le monde interdit"; fi
# Les seuls reseaux autorises en sortie : la VIP de la Gateway interne et le
# port Redis, dont l'adresse (REDIS_URL) n'est pas dans Git.
cidrs=$(yq -r ea '[.spec.egress[]? | select(.toCIDRSet) | .toCIDRSet[].cidr] | .[]' "$netpol" | grep -v -e '^null$' -e '^---$' | sort -u | tr '\n' ' ')
[ "$cidrs" = "10.0.0.0/8 10.0.20.192/32 " ] || fail "CIDRSet hors allowlist : $cidrs"
redis=$(yq -r ea '[.spec.egress[]? | select(.toCIDRSet) | select(.toCIDRSet[0].cidr == "10.0.0.0/8") | .toPorts[].ports[].port] | .[]' "$netpol" | grep -v -e '^null$' -e '^---$' | sort -u | tr '\n' ' ')
[ "$redis" = "6379 " ] || fail "le LAN ne porte que Redis : $redis"
# Chaque base n'accepte que son application.
grep -Fq 'cnpg.io/cluster: lasuite-docs-db' "$netpol" || fail "base Docs absente de la politique"
grep -Fq 'cnpg.io/cluster: lasuite-drive-db' "$netpol" || fail "base Drive absente de la politique"

# ------------------------------------------------------- limites CPU/RAM/stockage
declare -A paths=(
  [personal-docs]='backend backend["celery"] frontend yhub yhub["worker"] yhub["initDb"] docSpec jwtKeys["job"]'
  [personal-drive]='backend backend["celeryBeat"] backend["celeryWorkers"][0] frontend'
)
for app in "${!paths[@]}"; do
  for p in ${paths[$app]}; do
    for rq in requests.cpu requests.memory limits.cpu limits.memory; do
      v=$(val "select(.metadata.name == \"$app\") | .spec.source.helm.valuesObject.$p.resources.$rq" "$apps")
      [ -n "$v" ] || fail "$app : $p.resources.$rq manquant"
    done
  done
done
for rq in requests.cpu requests.memory limits.cpu limits.memory; do
  v=$(val ".spec.source.helm.valuesObject.resources.$rq" "$root/office-app.yaml")
  [ -n "$v" ] || fail "office : resources.$rq manquant"
done
for db in lasuite-docs-db lasuite-yhub-db lasuite-drive-db; do
  size=$(val "select(.kind == \"Cluster\" and .metadata.name == \"$db\") | .spec.storage.size" "$root/databases.yaml")
  [ -n "$size" ] || fail "$db : taille de stockage absente"
  [ "$size" = "5Gi" ] || fail "$db : stockage $size (attendu 5Gi)"
  sc=$(val "select(.kind == \"Cluster\" and .metadata.name == \"$db\") | .spec.storage.storageClass" "$root/databases.yaml")
  [ "$sc" = "longhorn-fast" ] || fail "$db : classe de stockage $sc"
done

# Les manifests rendus par la racine (le candidat reste hors des Argo roots).
for f in networkpolicy.yaml office-route.yaml; do
  grep -Fq -- "- $f" "$root/kustomization.yaml" || fail "$f non rendu par la kustomization"
done

echo "LASUITE_ISOLATION=PASS STATIC (manifests + tests, aucun deploiement)"
