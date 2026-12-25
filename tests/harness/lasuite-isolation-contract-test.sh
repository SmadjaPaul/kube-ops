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
  # PRD-155 : Authentik lit la source generee, plus aucun secret client dans Doppler ; le label du
  # blueprint force sa relecture quand la source change.
  grep -Fq "name: oidc-lasuite--$app" "$authentik/../values.yaml" || fail "$app : Secret du client non injecte dans Authentik"
  if grep -rq "authentik-blueprint-lasuite-$app\|APP_LASUITE_.*_OIDC_CLIENT_SECRET" "$authentik" "$authentik/../values.yaml"; then fail "$app : secret client encore lu dans Doppler"; fi
  grep -Fq 'smad.dev/reconcile:' "$bp" || fail "$app : label de relecture du blueprint absent"
  grep -Fq "name: oidc-lasuite--$app" "$authentik/lasuite-oidc-externalsecret.yaml" || fail "$app : source du secret client OIDC absente"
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
  grep -Fq 'is_active: true' <<<"$blk" || fail "$u : compte actif requis"
  grep -Fq 'name, "family"' <<<"$blk" || fail "$u : groupe family requis"
  grep -Eq 'password: !Env ' <<<"$blk" || fail "$u : mot de passe depuis l'environnement uniquement"
done

# PRD-155 : depot public, un job de PR lit tout ce que son runner monte. Aucun nom e2e dans un scale
# set ARC, aucun Secret dans le pod du scale set de PR, aucun mot de passe dans le workflow qui y tourne.
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
no_e2e_in_pr_runner() { # <repertoire du depot>
  local dir pr="$1/k8s/optional/github-actions-arc-kube-ops-pr/runner-application.yaml"
  [ -f "$pr" ] || return 1
  if grep -qE 'secretKeyRef|secretRef|secretName:|secret:' "$pr"; then return 1; fi
  while IFS= read -r dir; do
    if grep -rqiE 'e2e-credentials|E2E_[A-Z_]*PASSWORD|e2e-secret|(name|key|secretName): *[a-z-]*e2e' "$dir"; then return 1; fi
  done < <(find "$1/k8s/optional" -maxdepth 1 -type d -name 'github-actions-arc*')
  if grep -qE '\$\{\{[^}]*secrets|e2e-credentials' "$1/.github/workflows/lasuite-wopi.yaml"; then return 1; fi
}
no_e2e_in_pr_runner "$repo" || fail "mot de passe e2e lisible depuis un runner de PR"
# Fixtures negatives : volume de Secret, ExternalSecret e2e, secret GitHub dans le workflow.
neg="$(mktemp -d "${TMPDIR:-/tmp}/lasuite-isolation.XXXXXX")"
trap 'rm -rf "$neg"' EXIT
for c in volume externalsecret workflow; do
  mkdir -p "$neg/$c/k8s/optional" "$neg/$c/.github/workflows"
  cp -R "$repo/k8s/optional/github-actions-arc-kube-ops-pr" "$neg/$c/k8s/optional/"
  cp "$repo/.github/workflows/lasuite-wopi.yaml" "$neg/$c/.github/workflows/"
done
pr=k8s/optional/github-actions-arc-kube-ops-pr
no_e2e_in_pr_runner "$neg/volume" || fail "fixture de reference refusee"
echo '              - {name: creds, secret: {secretName: autre}}' >>"$neg/volume/$pr/runner-application.yaml"
echo 'metadata: {name: lasuite-arc-e2e, namespace: arc-runners-kube-ops-pr}' >"$neg/externalsecret/$pr/copie.yaml"
# shellcheck disable=SC2016 # expression GitHub litterale
echo '      E2E_PASSWORD: ${{ secrets.E2E_PASSWORD }}' >>"$neg/workflow/.github/workflows/lasuite-wopi.yaml"
for c in volume externalsecret workflow; do
  if no_e2e_in_pr_runner "$neg/$c"; then fail "fixture $c non detectee"; fi
done

# --------------------------------------------------------------- refus inter-user
[ "$(grep -c 'OIDC_CREATE_USER: "true"' "$apps")" = 2 ] || fail "OIDC_CREATE_USER : un compte local par personne, sur chaque application"
grep -Fq '"document_access":{"enabled":False' "$apps" || fail "Docs : acces d'un tiers aux documents refuse"
grep -Fq '"document_invitation":{"enabled":False' "$apps" || fail "Docs : invitation d'un tiers refusee"
grep -Fq '"item_access":{"enabled":False' "$apps" || fail "Drive : acces d'un tiers aux items refuse"
grep -Fq '"item_invitation":{"enabled":False' "$apps" || fail "Drive : invitation d'un tiers refusee"
grep -Fq '"users":{"enabled":True,"actions":["get_me"]' "$apps" || fail "API users : get_me seul"
grep -Fq 'INVITATION_VALIDITY_DURATION: "3600"' "$apps" || fail "invitation valable une heure"

# yhub -> Django : meme regle sur la base (nom public admis, HTTPS).
collab="$(val ".spec.source.helm.valuesObject.yhub.envVars.COLLABORATION_BACKEND_BASE_URL | select(. != null)" "$apps")"
[ "$collab" = "https://$(val ".spec.source.helm.valuesObject.backend.envVars.DJANGO_ALLOWED_HOSTS | select(. != null)" "$apps")" ] || fail "yhub : URL backend refusee par Django : $collab"

# --------------------------------------------------------- conversion de Docs
# y-provider : une replique, version de Docs (le chart pose `latest` et 3 repliques).
docs='select(.metadata.name == "personal-docs") | .spec.source'
[ "$(val "$docs | .helm.valuesObject.yProvider.replicas" "$apps")" = 1 ] || fail "y-provider : une replique"
[ "$(val "$docs | .helm.valuesObject.yProvider.image.tag" "$apps")" = "$(val "$docs | .targetRevision" "$apps")" ] || fail "y-provider : image a la version de Docs"
[ "$(val "$docs | .helm.valuesObject.yProvider.envVars.COLLABORATION_BACKEND_BASE_URL" "$apps")" = "$collab" ] || fail "y-provider : URL backend refusee par Django"
for line in 'Y_PROVIDER_API_BASE_URL: http://personal-docs-y-provider:443/api/' \
  'DOCSPEC_API_URL: http://personal-docs-docspec:4000/conversion' 'CONVERSION_UPLOAD_ENABLED: "True"'; do
  grep -Fq "$line" "$apps" || fail "conversion : $line"
done
# Port du pod y-provider : entree et sortie entre composants Docs seulement.
[ "$(grep -Fc '{port: "4444", protocol: TCP}' "$root/networkpolicy.yaml")" = 2 ] || fail "y-provider : port 4444 en entree et en sortie"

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
[ "$refused" = "/browser/[^/]+/admin/.* /browser/dist/admin/ /cool/adminws/ /cool/getMetrics " ] || fail "route office : chemins refuses : $refused"
first=$(yq -r ea '[.spec.rules[] | .backendRefs[0].name] | .[0]' "$office" | grep -v -e '^null$' -e '^---$' | head -1)
[ "$first" = "lasuite-deny" ] || fail "route office : la regle de refus doit passer avant les chemins WOPI"
# La route ne couvre pas les variantes encodees (%2F, //) : la console est desactivee a la source.
grep -Eq '^ +extra_params: ".* --o:admin_console\.enable=false( |")' "$root/office-app.yaml" || fail "Collabora : console admin desactivee a la source"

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
# Le seul reseau autorise en sortie est la VIP de la Gateway interne : une regle
# CIDR ne selectionne jamais un pod, Valkey et les bases passent par toEndpoints.
cidrs=$(yq -r ea '[.spec.egress[]? | select(.toCIDRSet) | .toCIDRSet[].cidr] | .[]' "$netpol" | grep -v -e '^null$' -e '^---$' | sort -u | tr '\n' ' ')
[ "$cidrs" = "10.0.20.192/32 " ] || fail "CIDRSet hors allowlist : $cidrs"
# Politiques qui autorisent <port> en sortie vers Valkey ou le stockage R2.
egress_to() { # <filtre yq sur une regle egress>
  yq -r ea "select(.kind == \"CiliumNetworkPolicy\") | select([.spec.egress[]? | select($1)] | length > 0) | .metadata.name" "$netpol" |
    grep -v -e '^null$' -e '^---$' | sort | tr '\n' ' '
}
valkey="$(egress_to '.toPorts[0].ports[0].port == "6379"')"
[ "$valkey" = "lasuite-docs lasuite-drive lasuite-drive-jobs " ] || fail "sortie Valkey : $valkey"
r2="$(egress_to '(.toFQDNs // [] | .[0].matchPattern) == "*.eu.r2.cloudflarestorage.com"')"
[ "$r2" = "lasuite-docs lasuite-docs-databases lasuite-drive lasuite-drive-database lasuite-drive-jobs " ] || fail "sortie R2 (medias et sauvegardes) : $r2"
# WOPI : par la Gateway, la sortie du client doit aussi nommer le pod servi.
wopi="$(egress_to '.toPorts[0].ports[0].port == "9980" and .toEndpoints[0].matchLabels["app.kubernetes.io/instance"] == "personal-office"')"
[ "$wopi" = "lasuite-drive " ] || fail "decouverte WOPI Drive -> Office : $wopi"
rappel="$(egress_to '.toPorts[0].ports[0].port == "8000" and .toEndpoints[0].matchLabels["app.kubernetes.io/instance"] == "personal-drive"')"
[ "$rappel" = "lasuite-office " ] || fail "rappel WOPI Office -> Drive : $rappel"
# Le chart Docs pose name=docs : un selecteur `impress` ne selectionne aucun pod.
if grep -Eq 'app\.kubernetes\.io/name: impress([,}]|$)' "$netpol"; then fail "selecteur de pods Docs inexistant (impress)"; fi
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

# ------------------------------------------------------- sauvegarde des medias
# L'alerte restic_backup_failed suit les noms *-restic-backup et *-restic-maintenance.
backup="$(kustomize build "$root/media-backup")" || fail "media-backup : rendu impossible"
crons="$(yq ea -r 'select(.kind == "CronJob") | .metadata.name' <<<"$backup" | grep -v '^---$' | sort | tr '\n' ' ')"
[ "$crons" = "lasuite-media-restic-backup lasuite-media-restic-maintenance " ] || fail "CronJobs de sauvegarde : $crons"
grep -Fq 'homelab-backup-lasuite/restic/media' <<<"$backup" || fail "depot restic des medias"
if grep -qE 'R2_RESTIC_WRITER_|RESTIC_BACKUP_PASSWORD|homelab-backup-restic' <<<"$backup"; then
  fail "identite ou mot de passe de sauvegarde partage"
fi
for bucket in docs:homelab-lasuite-docs drive:homelab-lasuite-drive; do
  grep -Fq "rclone copy $bucket " <<<"$backup" || fail "bucket non sauvegarde : $bucket"
done
grep -Eq '^  - media-backup$' "$root/kustomization.yaml" || fail "media-backup non rendu par la kustomization"

# Reseau des pods de sauvegarde : sortie EFFECTIVE, union de toutes les politiques qui les
# selectionnent (namespace et cluster), moins les refus. Les regles Cilium s'additionnent :
# lire la seule politique du composant ne prouve rien.
clusterwide="$repo/k8s/infrastructure/network/policies/clusterwide"
policies="$({ kustomize build "$root"; echo ---; kustomize build "$clusterwide"; } | yq ea -o=json '[select(.kind == "*NetworkPolicy")]' -)" || fail "politiques reseau : rendu impossible"
pods="$(yq ea -o=json '[select(.kind == "CronJob") | .spec.jobTemplate.spec.template.metadata.labels]' <<<"$backup" | jq -c 'unique')"
[ "$(jq length <<<"$pods")" = 1 ] || fail "pods de sauvegarde : labels differents entre CronJobs : $pods"
nslabels="$(yq -o=json '.metadata.labels' "$root/namespace.yaml")"
effective() { # <politiques JSON> : politiques retenues, puis destinations permises
  jq -r --argjson pods "$pods" --argjson ns "$nslabels" '
    def k: sub("^(k8s|any):"; "");
    ($pods[0] + {"io.kubernetes.pod.namespace": "lasuite"}
      + ($ns | with_entries(.key |= "io.cilium.k8s.namespace.labels." + .))) as $l
    | def selects: . as $s
        | all(($s.matchLabels // {}) | to_entries[]; $l[.key | k] == .value)
        and all(($s.matchExpressions // [])[]; . as $e | $l[$e.key | k] as $v
          | if $e.operator == "In" then any($e.values[]; . == $v)
            elif $e.operator == "NotIn" then all($e.values[]; . != $v)
            elif $e.operator == "Exists" then $v != null
            elif $e.operator == "DoesNotExist" then $v == null
            else error("operateur inconnu") end);
    def ports: [(.toPorts // [])[].ports[] | .port + "/" + (.protocol // "ANY")] | join(",");
    def dests: [to_entries[] | select(.key != "toPorts") | .key as $key | .value[]
        | if $key == "toEndpoints" then "pod:" + ((.matchLabels // {}) | with_entries(.key |= k) | tojson)
          elif $key == "toFQDNs" then "fqdn:" + (.matchName // ("motif:" + .matchPattern))
          else $key + ":" + tojson end];
    [.[] | select(.kind == "CiliumClusterwideNetworkPolicy" or .metadata.namespace == "lasuite")
      | if .kind == "NetworkPolicy" or has("specs") then error("politique non evaluee : " + .metadata.name) else . end
      | select((.spec.endpointSelector // null) != null and (.spec.endpointSelector | selects))] as $sel
    | [$sel[].spec.egressDeny[]? | select(has("toPorts") | not) | dests[]] as $denied
    | ("politiques " + ([$sel[].metadata.name] | sort | join(" "))),
      ([$sel[].spec.egress[]? | . as $r | ($r | dests) as $d
        | (if ($d | length) == 0 and ($r | has("toPorts")) then ["tout"] else $d end)[]
        | select(. as $x | $denied | index($x) | not) | . + " " + ($r | ports)] | unique | .[]),
      ("proxy-dns " + ([$sel[].spec.egress[]?.toPorts[]?.rules.dns[]?.matchPattern] | unique | join(",")))
  ' <<<"$1"
}
expected='politiques clusterwide-default-deny-audit clusterwide-dns-kubeapi clusterwide-gateway-http lasuite-default-deny lasuite-restic-backup
fqdn:a98efb1065ad3ae6b7259dce75f2a980.eu.r2.cloudflarestorage.com 443/TCP
pod:{"io.kubernetes.pod.namespace":"kube-system","k8s-app":"kube-dns"} 53/UDP,53/TCP
proxy-dns *'
got="$(effective "$policies")" || fail "sortie des pods de sauvegarde : evaluation impossible"
[ "$got" = "$expected" ] || fail "sortie des pods de sauvegarde :
$got"
# Fixtures negatives : sans le refus, avec un motif R2 large, avec une politique de plus.
own='(.[] | select(.metadata.name == "lasuite-restic-backup") | .spec)'
for mutation in "del($own.egressDeny)" \
  "$own.egress[0].toFQDNs = [{matchPattern: \"*.eu.r2.cloudflarestorage.com\"}]" \
  '. + [{kind: "CiliumNetworkPolicy", metadata: {name: "x", namespace: "lasuite"}, spec: {endpointSelector: {}, egress: [{toEntities: ["world"]}]}}]'; do
  mutated="$(jq -c "$mutation" <<<"$policies")"
  [ "$(effective "$mutated")" != "$expected" ] || fail "fixture reseau non detectee : $mutation"
done
# Un seul nom R2 suffit tant que les deux clients gardent le bucket dans le chemin.
[ "$(grep -A1 -E 'name: RCLONE_CONFIG_(DOCS|DRIVE)_PROVIDER$' <<<"$backup" | grep -c 'value: Cloudflare')" = 2 ] || fail "rclone : fournisseur Cloudflare (bucket dans le chemin)"
if grep -qiE 'force_path_style|bucket.lookup' <<<"$backup"; then fail "adressage S3 modifie : revoir le nom R2 autorise"; fi

# Les manifests rendus par la racine (le candidat reste hors des Argo roots).
for f in networkpolicy.yaml office-route.yaml; do
  grep -Fq -- "- $f" "$root/kustomization.yaml" || fail "$f non rendu par la kustomization"
done

echo "LASUITE_ISOLATION=PASS STATIC (manifests + tests, aucun deploiement)"
