#!/usr/bin/env bash
# PRD-146 : contrat statique de la qualification de La Suite (k8s/optional/lasuite) :
#   1. la cartographie (docs/operations/lasuite-secrets.md) porte exactement les 18 cles
#      Doppler que les ExternalSecrets lisent dans doppler-cluster ;
#   2. le controle de presence repond present/absent par nom, sans demander de valeur ;
#   3. les manifests CNPG (WAL + sauvegarde R2) et Valkey (limites CPU/RAM/stockage) sont
#      declares et se rendent.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
map_doc="$repo_root/docs/operations/lasuite-secrets.md"
check_script="$repo_root/scripts/doppler-presence-check.sh"
app_dir="$repo_root/k8s/optional/lasuite"
expected_keys=18
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "LASUITE_SECRETS=FAIL $*" >&2; exit 1; }
# yq eval-all separe les resultats par `---` : on ne garde que les valeurs.
yval() { yq eval-all -r "$1" "$2" | grep -v '^---$'; }

for tool in yq kustomize python3; do command -v "$tool" >/dev/null || fail "reason=tool_missing tool=$tool"; done

# 1. Cartographie : 18 noms, egaux aux cles declarees dans Git.
# shellcheck disable=SC2016 # le motif contient des backticks literaux
grep -oE '^\| `[A-Z0-9_]+`' "$map_doc" | sed 's/^| `//; s/`$//' | LC_ALL=C sort -u >"$tmp/map"
yq eval-all -r 'select(.kind == "ExternalSecret") | .spec.data[]?.remoteRef.key' \
  "$app_dir/secrets.yaml" "$app_dir/office-secret.yaml" | grep -E '^[A-Z0-9_]+$' | LC_ALL=C sort -u >"$tmp/git"
[ "$(grep -c . "$tmp/map")" -eq "$expected_keys" ] ||
  fail "reason=map_count count=$(grep -c . "$tmp/map") expected=$expected_keys"
diff -u "$tmp/git" "$tmp/map" >"$tmp/diff" || { head -20 "$tmp/diff" >&2; fail "reason=map_drift"; }

# 2. Controle de presence : par nom, jamais par valeur.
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

grep -v '^APP_LASUITE_OFFICE_ADMIN_USERNAME$' "$tmp/map" >"$tmp/without_one"
names_json "$tmp/without_one" >"$tmp/partial.json"
rc="$(run_check "$tmp/partial.json" "$tmp/out_partial")"
[ "$rc" -eq 1 ] || fail "reason=check_rc_absent rc=$rc"
grep -qx 'ABSENT APP_LASUITE_OFFICE_ADMIN_USERNAME' "$tmp/out_partial" || fail "reason=absent_line"

# Le controle n'a jamais demande une valeur : chaque appel du faux Doppler porte
# --only-names, sinon le faux aurait refuse (code 3) et le test serait rouge.
if grep -v -- '--only-names' "$tmp/log" | grep -q .; then
  fail "reason=value_requested"
fi

# 3. Manifests CNPG et Valkey, asserts sur le rendu complet.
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
eq 'select(.kind == "ObjectStore") | .metadata.name' lasuite-cnpg-r2 no_objectstore
eq 'select(.kind == "ObjectStore") | .spec.configuration.destinationPath' s3://homelab-backup-cnpg/homelab/lasuite objectstore_destination
eq 'select(.kind == "ObjectStore") | .spec.instanceSidecarConfiguration.env[] | select(.name == "AWS_REQUEST_CHECKSUM_CALCULATION") | .value' when_required no_r2_checksum_env
eq 'select(.kind == "ExternalSecret") | .spec.data[] | select(.remoteRef.key == "R2_CNPG_WRITER_ACCESS_KEY_ID") | .secretKey' AWS_ACCESS_KEY_ID no_r2_credentials

# Limites CPU/RAM, stockage et posture de securite du Deployment Valkey.
while IFS='|' read -r path expected; do
  eq "select(.kind == \"Deployment\" and .metadata.name == \"lasuite-valkey\") | $path" "$expected" valkey_field
done <<'FIELDS'
.spec.template.spec.containers[0].resources.requests.cpu|50m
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
