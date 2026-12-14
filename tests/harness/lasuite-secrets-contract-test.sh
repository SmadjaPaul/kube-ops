#!/usr/bin/env bash
# PRD-146 / PRD-154 / PRD-155 : contrat statique de la qualification de La Suite
# (k8s/optional/lasuite) :
#   1. la cartographie (docs/operations/lasuite-secrets.md) porte exactement les 5 cles
#      Doppler que les ExternalSecrets lisent dans doppler-cluster (les cles S3 emises
#      par OpenTofu) ;
#   2. aucune cle interne (cle de session Django, compte administrateur Office, URL Valkey,
#      URI PostgreSQL Yhub, secrets clients OIDC, cles de preuve WOPI) n'est lue dans
#      doppler-cluster : elle nait dans le cluster (D-2026-11-20-04) ; une fixture
#      negative doit etre refusee ;
#   3. le controle de presence repond present/absent par nom, sans demander de valeur ;
#   4. chaque cle interne vient de la source attendue (generateur ESO, copie k8s-auth,
#      Secret CNPG genere ou valeur en clair) et les charts lisent toujours les memes cles ;
#   5. les manifests CNPG (WAL + sauvegarde R2) et Valkey (limites CPU/RAM/stockage) sont
#      declares et se rendent.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
map_doc="$repo_root/docs/operations/lasuite-secrets.md"
check_script="$repo_root/scripts/doppler-presence-check.sh"
app_dir="$repo_root/k8s/optional/lasuite"
expected_keys=5
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "LASUITE_SECRETS=FAIL $*" >&2; exit 1; }
# yq eval-all separe les resultats par `---` : on ne garde que les valeurs.
yval() { yq eval-all -r "$1" "$2" | grep -v '^---$'; }

for tool in yq kustomize python3; do command -v "$tool" >/dev/null || fail "reason=tool_missing tool=$tool"; done

# 1. Cartographie : 5 noms (cles S3 et endpoint R2), egaux aux cles declarees dans Git.
# shellcheck disable=SC2016 # le motif contient des backticks literaux
grep -oE '^\| `[A-Z0-9_]+`' "$map_doc" | sed 's/^| `//; s/`$//' | LC_ALL=C sort -u >"$tmp/map"
yq eval-all -r 'select(.kind == "ExternalSecret") | .spec.data[]?.remoteRef.key' \
  "$app_dir/secrets.yaml" "$app_dir/office-secret.yaml" | grep -E '^[A-Z0-9_]+$' | LC_ALL=C sort -u >"$tmp/git"
[ "$(grep -c . "$tmp/map")" -eq "$expected_keys" ] ||
  fail "reason=map_count count=$(grep -c . "$tmp/map") expected=$expected_keys"
diff -u "$tmp/git" "$tmp/map" >"$tmp/diff" || { head -20 "$tmp/diff" >&2; fail "reason=map_drift"; }

# Les noms correspondent aux sorties Doppler du root grafana-cloud (PRD-147) ;
# verifier chaque paire cote application, pas seulement la coherence de la documentation.
for app in docs drive; do
  upper_app="$(printf '%s' "$app" | tr '[:lower:]' '[:upper:]')"
  for key in ACCESS_KEY_ID SECRET_ACCESS_KEY; do
    actual="$(yval "select(.kind == \"ExternalSecret\" and .metadata.name == \"lasuite-$app-runtime\") | .spec.data[] | select(.secretKey == \"AWS_S3_$key\") | .remoteRef.key" "$app_dir/secrets.yaml")"
    [ "$actual" = "R2_LASUITE_${upper_app}_${key}" ] || fail "reason=s3_reference app=$app key=$key actual=$actual"
  done
done

# 2. Cles internes : jamais lues dans doppler-cluster (D-2026-11-20-04).
internal_keys="$tmp/internal-keys"
cat >"$internal_keys" <<'KEYS'
APP_LASUITE_DOCS_DJANGO_SECRET_KEY
APP_LASUITE_DOCS_OIDC_CLIENT_ID
APP_LASUITE_DOCS_OIDC_CLIENT_SECRET
APP_LASUITE_DOCS_REDIS_URL
APP_LASUITE_DRIVE_DJANGO_SECRET_KEY
APP_LASUITE_DRIVE_OIDC_CLIENT_ID
APP_LASUITE_DRIVE_OIDC_CLIENT_SECRET
APP_LASUITE_DRIVE_REDIS_URL
APP_LASUITE_OFFICE_ADMIN_PASSWORD
APP_LASUITE_OFFICE_ADMIN_USERNAME
APP_LASUITE_OFFICE_WOPI_PROOF_PRIVATE_PEM
APP_LASUITE_OFFICE_WOPI_PROOF_PUBLIC_PEM
APP_LASUITE_YHUB_POSTGRES_URI
APP_LASUITE_YHUB_REDIS_URL
KEYS

internal_keys_in_doppler() { # <repertoire de l'app> -> cles internes lues dans doppler-cluster
  local read
  read="$(yq eval-all -r 'select(.kind == "ExternalSecret" and .spec.secretStoreRef.name == "doppler-cluster") | .spec.data[]?.remoteRef.key' \
    "$1/secrets.yaml" "$1/office-secret.yaml")" || return 1
  grep -Fx -f "$internal_keys" <<<"$read" || true
}
leaks="$(internal_keys_in_doppler "$app_dir")"
[ -z "$leaks" ] || fail "reason=internal_key_in_doppler keys=$(tr '\n' ',' <<<"$leaks")"

# Fixture negative : une cle interne lue dans doppler-cluster doit etre refusee.
neg="$tmp/neg"
mkdir -p "$neg"
cp "$app_dir"/*.yaml "$neg/"
yq -i '(select(.kind == "ExternalSecret" and .metadata.name == "lasuite-docs-runtime") | .spec.data[0].remoteRef.key) = "APP_LASUITE_DOCS_DJANGO_SECRET_KEY"' "$neg/secrets.yaml"
[ -n "$(internal_keys_in_doppler "$neg")" ] || fail "reason=fixture_internal_key_not_detected"

# 3. Controle de presence : par nom, jamais par valeur.
fake="$tmp/doppler"
cat >"$fake" <<'FAKE'
#!/usr/bin/env bash
# Faux Doppler du test : ne repond qu'a la liste des noms, refuse toute valeur.
printf '%s\n' "$*" >>"${FAKE_DOPPLER_LOG:?}"
case " $* " in *" --only-names "*) cat "${FAKE_DOPPLER_NAMES:?}" ;; *) echo "value requested" >&2; exit 3 ;; esac
FAKE
chmod +x "$fake"
: >"$tmp/log"

run_check() { # <fichier de noms> <sortie> : code de retour sur stdout
  DOPPLER_SAFE_BIN="$fake" FAKE_DOPPLER_LOG="$tmp/log" FAKE_DOPPLER_NAMES="$1" \
    bash "$check_script" >"$2" 2>"$tmp/err"
  echo $?
}
names_json() { # <fichier de cles> -> tableau JSON de noms
  python3 -I -c 'import json,sys;print(json.dumps([l.strip() for l in open(sys.argv[1]) if l.strip()]))' "$1"
}

names_json "$tmp/map" >"$tmp/all.json"
rc="$(run_check "$tmp/all.json" "$tmp/out_all")"
[ "$rc" -eq 0 ] || fail "reason=check_rc_present rc=$rc"
grep -qx "PRESENCE=PASS present=$expected_keys absent=0 total=$expected_keys" "$tmp/out_all" ||
  fail "reason=summary_present"

grep -v '^R2_LASUITE_DRIVE_SECRET_ACCESS_KEY$' "$tmp/map" >"$tmp/without_one"
names_json "$tmp/without_one" >"$tmp/partial.json"
rc="$(run_check "$tmp/partial.json" "$tmp/out_partial")"
[ "$rc" -eq 1 ] || fail "reason=check_rc_absent rc=$rc"
grep -qx 'ABSENT R2_LASUITE_DRIVE_SECRET_ACCESS_KEY' "$tmp/out_partial" || fail "reason=absent_line"

# Le controle n'a jamais demande une valeur : chaque appel du faux Doppler porte
# --only-names, sinon le faux aurait refuse (code 3) et le test serait rouge.
if grep -v -- '--only-names' "$tmp/log" | grep -q .; then
  fail "reason=value_requested"
fi

# 4. Sources des cles internes : generateur ESO, Secret CNPG genere, valeur en clair.
es_spec() { # <nom ExternalSecret> <expression yq> [fichier]
  yq eval-all -r "select(.kind == \"ExternalSecret\" and .metadata.name == \"$1\") | $2" \
    "${3:-$app_dir/secrets.yaml}" | grep -v '^---$' || true
}
gen_keys() { # <nom du generateur Password> -> cles produites par le generateur
  yq eval-all -r "select(.kind == \"Password\" and .metadata.name == \"$1\") | .spec.secretKeys[]" \
    "$app_dir/secrets.yaml" "$app_dir/office-secret.yaml" | grep -v '^---$' || true
}
chart_refs() { # <nom de Secret> -> cles lues par les charts dans ce Secret
  yq eval-all -r "select(.kind == \"Application\") | .. | select(has(\"secretKeyRef\")) | select(.secretKeyRef.name == \"$1\") | .secretKeyRef.key" \
    "$app_dir/apps.yaml" "$app_dir/office-app.yaml" | grep -v '^---$' || true
}
produced_keys() { # <nom ExternalSecret> <fichier> -> cles ecrites dans le Secret cible
  local es="$1" file="$2" gen
  {
    es_spec "$es" '.spec.data[]?.secretKey' "$file"
    while read -r gen; do gen_keys "$gen"; done <<<"$(es_spec "$es" '.spec.dataFrom[]?.sourceRef.generatorRef.name' "$file")"
    es_spec "$es" '(.spec.target.template.data // {}) | keys | .[]' "$file"
  } | grep -v '^null$' | LC_ALL=C sort -u
}

# La cle de session Django : generee dans le cluster, une seule fois (CreatedOnce).
for app in docs drive; do
  es="lasuite-${app}-runtime"
  gen="lasuite-${app}-django-secret-key"
  [ "$(es_spec "$es" '.spec.refreshPolicy')" = "CreatedOnce" ] || fail "reason=refresh_policy es=$es"
  [ "$(es_spec "$es" '.spec.target.creationPolicy')" = "Orphan" ] || fail "reason=creation_policy es=$es"
  [ "$(es_spec "$es" '.spec.dataFrom[]?.sourceRef.generatorRef.name')" = "$gen" ] || fail "reason=generator_ref es=$es"
  grep -qx "DJANGO_SECRET_KEY" <<<"$(gen_keys "$gen")" || fail "reason=generator_keys generator=$gen"
done

# Les secrets clients OIDC (PRD-155) : copies via le store k8s-auth (source T3 dans
# `auth`), jamais depuis Doppler. L'identifiant du client est un litteral Git (T10).
oidc_store_ok() { # <repertoire de l'app>
  for app in docs drive; do
    [ "$(es_spec "lasuite-$app-oidc" '.spec.secretStoreRef.name' "$1/secrets.yaml")" = "k8s-auth" ] || return 1
    [ "$(es_spec "lasuite-$app-oidc" '.spec.data[]?.remoteRef.key' "$1/secrets.yaml")" = "oidc-lasuite--$app" ] || return 1
  done
}
oidc_store_ok "$app_dir" || fail "reason=oidc_source_not_in_cluster"
# Fixture negative : une copie OIDC lue dans doppler-cluster doit etre refusee.
neg2="$tmp/neg2"; mkdir -p "$neg2"; cp "$app_dir"/*.yaml "$neg2/"
yq -i '(select(.kind == "ExternalSecret" and .metadata.name == "lasuite-docs-oidc") | .spec.secretStoreRef.name) = "doppler-cluster"' "$neg2/secrets.yaml"
oidc_store_ok "$neg2" && fail "reason=fixture_oidc_doppler_not_detected"

# Le compte administrateur Office : genere dans le cluster, sans store externe.
[ "$(es_spec lasuite-office-admin '.spec.refreshPolicy' "$app_dir/office-secret.yaml")" = "CreatedOnce" ] ||
  fail "reason=refresh_policy es=lasuite-office-admin"
[ "$(es_spec lasuite-office-admin '.spec.target.creationPolicy' "$app_dir/office-secret.yaml")" = "Orphan" ] ||
  fail "reason=creation_policy es=lasuite-office-admin"
[ -z "$(es_spec lasuite-office-admin '(.spec.secretStoreRef.name // "")' "$app_dir/office-secret.yaml")" ] ||
  fail "reason=office_admin_store es=lasuite-office-admin"
grep -qx "username" <<<"$(gen_keys lasuite-office-admin)" || fail "reason=generator_keys generator=lasuite-office-admin"
grep -qx "password" <<<"$(gen_keys lasuite-office-admin)" || fail "reason=generator_keys generator=lasuite-office-admin"

# Les charts lisent les memes cles : chaque secretKeyRef pointe vers une cle produite.
for pair in "lasuite-docs-runtime secrets.yaml" "lasuite-drive-runtime secrets.yaml" \
  "lasuite-docs-oidc secrets.yaml" "lasuite-drive-oidc secrets.yaml" \
  "lasuite-office-admin office-secret.yaml"; do
  set -- $pair
  produced="$(produced_keys "$1" "$app_dir/$2")"
  while read -r ref; do
    [ -n "$ref" ] || continue
    grep -qx "$ref" <<<"$produced" || fail "reason=chart_key_missing secret=$1 key=$ref"
  done <<<"$(chart_refs "$1")"
done

# L'URI PostgreSQL de Yhub vient du Secret CNPG genere (<cluster>-app), plus de Doppler.
grep -qx "uri" <<<"$(chart_refs lasuite-yhub-db-app)" || fail "reason=yhub_pg_source"
[ -z "$(chart_refs lasuite-yhub-runtime)" ] || fail "reason=yhub_runtime_secret_still_used"

# L'URL Valkey est une valeur publique : Service interne, sans mot de passe.
valkey_urls="$(grep -hoE 'redis://[^" ]+' "$app_dir"/*.yaml | LC_ALL=C sort -u)"
[ "$(grep -c . <<<"$valkey_urls")" -ge 4 ] || fail "reason=valkey_url_count"
grep -qvE '^redis://lasuite-valkey\.lasuite\.svc\.cluster\.local:6379/[0-9]+$' <<<"$valkey_urls" &&
  fail "reason=valkey_url_not_internal"

# 5. Manifests CNPG et Valkey, asserts sur le rendu complet.
rendered="$tmp/rendered.yaml"
kustomize build "$app_dir" >"$rendered"
eq() { # <expr yq> <valeur attendue> <raison>
  got="$(yval "$1" "$rendered")"; [ "$got" = "$2" ] || fail "reason=$3 got=$got expected=$2"
}
clusters="$(yval 'select(.kind == "Cluster") | .metadata.name' "$rendered")"
[ "$(grep -c . <<<"$clusters")" -eq 3 ] || fail "reason=cluster_count"
for cluster in lasuite-docs-db lasuite-yhub-db lasuite-drive-db; do
  eq "select(.kind == \"Cluster\" and .metadata.name == \"$cluster\") | .spec.plugins[]?.isWALArchiver" true no_wal_archiver
  eq "select(.kind == \"Cluster\" and .metadata.name == \"$cluster\") | .spec.plugins[]?.parameters.barmanObjectName" lasuite-cnpg-r2 no_objectstore_ref
  eq "select(.kind == \"ScheduledBackup\" and .spec.cluster.name == \"$cluster\") | .spec.method" plugin scheduled_backup_method
done
# CNPG ne genere <cluster>-app que si le cluster declare son role proprietaire.
eq 'select(.kind == "Cluster" and .metadata.name == "lasuite-yhub-db") | .spec.bootstrap.initdb.owner' yhub yhub_db_owner
eq 'select(.kind == "ObjectStore") | .metadata.name' lasuite-cnpg-r2 no_objectstore
eq 'select(.kind == "ObjectStore") | .spec.configuration.destinationPath' s3://homelab-backup-lasuite/cnpg objectstore_destination
eq 'select(.kind == "ObjectStore") | .spec.instanceSidecarConfiguration.env[] | select(.name == "AWS_REQUEST_CHECKSUM_CALCULATION") | .value' when_required no_r2_checksum_env
eq 'select(.kind == "ExternalSecret" and .metadata.name == "lasuite-cnpg-r2-credentials") | .spec.data[] | select(.remoteRef.key == "R2_LASUITE_BACKUP_WRITER_ACCESS_KEY_ID") | .secretKey' AWS_ACCESS_KEY_ID no_r2_credentials
# PRD-52 : aucune identite de sauvegarde partagee dans le namespace lasuite.
if grep -qE 'R2_CNPG_WRITER_|R2_RESTIC_WRITER_|RESTIC_BACKUP_PASSWORD|homelab-backup-(cnpg|restic)' "$rendered"; then
  fail "reason=shared_backup_identity"
fi

# Limites CPU/RAM, stockage et posture de securite du Deployment Valkey.
while IFS='|' read -r path expected; do
  eq "select(.kind == \"Deployment\" and .metadata.name == \"lasuite-valkey\") | $path" "$expected" valkey_field
done <<'FIELDS'
.spec.template.spec.containers[0].resources.requests.cpu|10m
.spec.template.spec.containers[0].resources.requests.memory|128Mi
.spec.template.spec.containers[0].resources.limits.cpu|1
.spec.template.spec.containers[0].resources.limits.memory|512Mi
.spec.template.spec.volumes[0].emptyDir.sizeLimit|256Mi
.spec.template.spec.containers[0].image|valkey/valkey:9.2.0-alpine@sha256:c8e2d17498838af5d91e12eb7c11220b3434a7b7131a333e3af52ad5e0b80882
.spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem|true
.spec.template.spec.containers[0].securityContext.allowPrivilegeEscalation|false
.spec.template.spec.containers[0].securityContext.capabilities.drop[0]|ALL
.spec.template.spec.securityContext.runAsNonRoot|true
FIELDS
eq 'select(.kind == "Service" and .metadata.name == "lasuite-valkey") | .spec.ports[0].port' 6379 valkey_service_port
# Le scan semgrep de la CI refuse une limite CPU fractionnaire dans un fichier nouveau.
if yval '.. | select(has("limits")) | .limits.cpu' "$rendered" | grep -qE '^[0-9]{1,3}m$'; then
  fail "reason=fractional_cpu_limit"
fi
grep -qx '  - valkey.yaml' "$app_dir/kustomization.yaml" || fail "reason=valkey_not_rendered"
grep -qx '  - backup.yaml' "$app_dir/kustomization.yaml" || fail "reason=backup_not_rendered"

echo "LASUITE_SECRETS=PASS keys=$expected_keys clusters=$(grep -c . <<<"$clusters")"
