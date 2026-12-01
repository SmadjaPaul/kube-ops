#!/usr/bin/env bash
# PLT-692 : contrat de version du drill de restauration MySQL d'invoice-ninja.
#
# Le drill de restauration doit importer le dump dans la MEME version de serveur
# que la production (k8s/applications/business/invoice-ninja/mysql.yaml). Un ecart
# (8.4 dans le drill, 9.7 en production) rend le drill incapable de prouver la
# restaurabilite de la production : le dump peut etre rejete par le serveur de
# production, et un PASS sur un autre serveur ne prouve rien.
#
# Le controle compare l'image (tag ET digest) de chaque conteneur du CronJob de
# drill a l'image du StatefulSet MySQL et refuse tout ecart. Les fixtures
# negatives (version plus ancienne, digest different, tag different, drill vide)
# sont baties dans un bac a sable `mktemp` : elles prouvent que le controle
# refuse bien un ecart et ne passe pas par hasard.
#
# Usage : bash tests/harness/invoice-mysql-drill-version-contract-test.sh
# Lecture seule : aucun acces cluster, aucun secret, aucune ecriture dans le depot.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
app_dir="$repo_root/k8s/applications/business/invoice-ninja"
server_manifest="$app_dir/mysql.yaml"
drill_manifest="$app_dir/restore-drill.yaml"
backup_manifest="$app_dir/backup-logical.yaml"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/invoice-drill-version.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "INVOICE_MYSQL_DRILL_VERSION=FAIL $*" >&2
  exit 1
}

command -v yq >/dev/null 2>&1 || fail "yq est requis"
[[ -f "$server_manifest" ]] || fail "manifeste serveur absent : $server_manifest"
[[ -f "$drill_manifest" ]] || fail "manifeste de drill absent : $drill_manifest"

# Image du serveur de production : le conteneur MySQL du StatefulSet.
server_image() { # <manifeste>
  yq -r 'select(.kind == "StatefulSet" and .metadata.name == "invoice-ninja-mysql")
    | .spec.template.spec.containers[] | select(.name == "mysql") | .image' "$1"
}

# Images du drill : une par ligne (conteneurs puis initContainers du CronJob).
drill_images() { # <manifeste>
  yq -r 'select(.kind == "CronJob" and .metadata.name == "invoice-ninja-mysql-restore-drill")
    | (.spec.jobTemplate.spec.template.spec.containers[]?.image),
      (.spec.jobTemplate.spec.template.spec.initContainers[]?.image)' "$1"
}

# check_alignment <manifeste serveur> <manifeste drill> : ecrit les violations sur
# stdout, renvoie 1 des qu'il y en a une, 0 sinon.
check_alignment() {
  local server="$1" drill="$2" rc=0 count=0 img expected
  expected="$(server_image "$server")"
  if [[ -z "$expected" || "$expected" == "null" ]]; then
    echo "image serveur introuvable dans $server"
    return 1
  fi
  if [[ "$expected" != *@sha256:* ]]; then
    echo "image serveur non epinglee par digest : $expected"
    rc=1
  fi
  while IFS= read -r img; do
    [[ -n "$img" ]] || continue
    count=$((count + 1))
    if [[ "$img" != "$expected" ]]; then
      echo "ecart de version : drill=$img serveur=$expected"
      rc=1
    fi
  done < <(drill_images "$drill")
  if [[ "$count" -eq 0 ]]; then
    echo "aucun conteneur de drill trouve dans $drill"
    rc=1
  fi
  return "$rc"
}

# ---- le drill et le serveur sont sur la meme version --------------------------------
if ! check_alignment "$server_manifest" "$drill_manifest" >"$tmp/alignment.out" 2>&1; then
  fail "le drill n'importe pas dans la version du serveur : $(tr '\n' ' ' <"$tmp/alignment.out")"
fi

# La sauvegarde logique est produite par le meme serveur : un dump d'une autre
# version n'est pas ce que la production restaure.
backup_image="$(yq -r 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.containers[]?.image' "$backup_manifest")"
[[ "$backup_image" == "$(server_image "$server_manifest")" ]] ||
  fail "la sauvegarde logique utilise une autre version que le serveur : $backup_image"

# ---- le drill restaure bien dans une instance vide ---------------------------------
drill_data="$(yq -r 'select(.kind == "ConfigMap" and .metadata.name == "invoice-ninja-mysql-restore-drill")
  | .data | to_entries[] | .value' "$drill_manifest")"
[[ -n "$drill_data" ]] || fail "scripts du drill introuvables dans $drill_manifest"
grep -q 'initialize-insecure' <<<"$drill_data" ||
  fail "le drill doit partir d'une instance vide (initialize-insecure absent)"
grep -q 'CREATE DATABASE ninja' <<<"$drill_data" ||
  fail "le drill doit creer la base ninja avant d'importer le dump"
grep -qF "< \"\$DUMP\"" <<<"$drill_data" ||
  fail "le drill doit importer le dump dans la base restauree"
grep -q 'RESTORE_DRILL=PASS' <<<"$drill_data" ||
  fail "le drill doit produire la marque RESTORE_DRILL=PASS"
if grep -q 'Server upgrade from' <<<"$drill_data"; then
  fail "le drill attend encore une montee en place 8.4 -> 9.7 : obsolete depuis la montee de la production"
fi

# ---- fixtures negatives : le controle refuse un ecart de version --------------------
prod_image="$(server_image "$server_manifest")"
prod_tag="${prod_image%%@*}"
prod_digest="${prod_image#*@}"
older_image='mysql:8.4.13@sha256:a81d043930e51745522bd5c430961cf8286f0a23f0a9a2a6e0108f7ea71b0902'
other_tag_image="${prod_tag%:*}:9.7.5@${prod_digest}"
other_digest_image="${prod_tag}@sha256:1111111111111111111111111111111111111111111111111111111111111111"

# variant <image de remplacement> : copie du drill ou toutes les images de
# production sont remplacees (le reste du manifeste est inchange).
variant() { # <image de remplacement> <sortie>
  sed "s|$prod_image|$1|g" "$drill_manifest" >"$2"
}

expect_refused() { # <libelle> <manifeste de drill>
  local label="$1" drill="$2"
  if check_alignment "$server_manifest" "$drill" >"$tmp/variant.out" 2>&1; then
    fail "le controle a accepte un ecart de version ($label)"
  fi
  grep -q 'ecart de version' "$tmp/variant.out" ||
    fail "le controle n'a pas signale l'ecart ($label) : $(tr '\n' ' ' <"$tmp/variant.out")"
}

variant "$older_image" "$tmp/older.yaml"
expect_refused "version plus ancienne" "$tmp/older.yaml"

variant "$other_tag_image" "$tmp/other-tag.yaml"
expect_refused "tag different" "$tmp/other-tag.yaml"

variant "$other_digest_image" "$tmp/other-digest.yaml"
expect_refused "digest different" "$tmp/other-digest.yaml"

# Un drill sans conteneur ne prouve rien : le controle doit le refuser aussi.
printf '%s\n' 'kind: ConfigMap' 'metadata: { name: vide }' >"$tmp/empty.yaml"
if check_alignment "$server_manifest" "$tmp/empty.yaml" >"$tmp/empty.out" 2>&1; then
  fail "le controle a accepte un drill sans conteneur"
fi

printf '%s\n' 'INVOICE_MYSQL_DRILL_VERSION=PASS'
