#!/usr/bin/env bash
# Composant components/sqlite-copie (Mealie, Trilium, TREK, recos) : le hook ne laisse aucun fichier partiel et
# garde la dernière bonne copie en cas d'échec ; la restauration la remet en place sans rien
# supprimer ; le rendu de chaque application vise sa base et garde la ConfigMap dans le backup.
# Statique : fichiers temporaires et rendu Kustomize local, aucun accès cluster.
set -euo pipefail
cd "$(dirname "$0")/../.."
composant=k8s/components/sqlite-copie
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "SQLITE_COPIE_COMMUNE_TEST=FAIL $1"; exit 1; }
for outil in kustomize yq jq python3; do
  command -v "$outil" >/dev/null || { echo "SQLITE_COPIE_COMMUNE_TEST=BLOCKED missing_tool=$outil"; exit 2; }
done

cat >"$tmp/sql.py" <<'PY'
import sqlite3
import sys

connexion = sqlite3.connect(sys.argv[1])
connexion.executescript(sys.argv[2])
connexion.commit()
PY

# --- scripts, sur une base WAL puis sur une base à journal d'annulation -------------------
for mode in wal delete; do
  d="$tmp/$mode"
  mkdir "$d"
  base="$d/app.db"
  sql() { python3 "$tmp/sql.py" "$base" "$1"; }
  hook() { SQLITE_BASE="$base" python3 "$composant/copie-sqlite.py" >/dev/null 2>&1; }
  restaurer() { SQLITE_BASE="$base" python3 "$composant/restaurer-sqlite.py" >/dev/null 2>&1; }
  sans_partiel() { [[ -z "$(find "$d" -name '*.partiel*')" ]] || fail "$mode: partiel laissé après $1"; }

  if hook; then fail "$mode: base absente acceptée"; fi
  [[ ! -e $base ]] || fail "$mode: base vide créée"

  sql "pragma journal_mode=$mode; create table t (n integer check (n > 0)); insert into t values (1);"
  hook || fail "$mode: copie refusée"
  sans_partiel "succès"
  cp "$d/sauvegarde/app.db" "$d/bonne"

  sql "pragma ignore_check_constraints=on; insert into t values (-1);"
  if hook; then fail "$mode: base en échec d'intégrité acceptée"; fi
  sans_partiel "échec d'intégrité"
  cmp -s "$d/bonne" "$d/sauvegarde/app.db" || fail "$mode: bonne copie écrasée"

  : >"$d/sauvegarde/app.db"
  cp "$base" "$d/en-place"
  if restaurer; then fail "$mode: copie vide acceptée"; fi
  cmp -s "$d/en-place" "$base" || fail "$mode: base modifiée après copie vide"

  cp "$d/bonne" "$d/sauvegarde/app.db"
  : >"$base-journal" # reste d'un arrêt brutal
  restaurer || fail "$mode: restauration"
  cmp -s "$d/bonne" "$base" || fail "$mode: base non remplacée"
  [[ ! -e "$base-journal" ]] || fail "$mode: journal laissé à côté de la copie restaurée"
  [[ -n "$(find "$d" -path '*avant-restauration-*/app.db')" ]] || fail "$mode: ancienne base perdue"
  [[ -n "$(find "$d" -path '*avant-restauration-*/app.db-journal')" ]] || fail "$mode: ancien journal perdu"
done

# --- rendu de chaque application ----------------------------------------------------------
verifier() { # <racine> <application> <base> <volume> <uid du sidecar>
  local rendu="$tmp/$2.json"
  kustomize build "$1" | yq -o=json -I=0 '.' | jq -s . >"$rendu"
  jq -e --arg app "$2" --arg base "$3" --arg volume "$4" --argjson uid "$5" '
    (.[] | select(.kind == "Deployment" and .metadata.name == $app) | .spec.template) as $t
    | ($t.spec.containers[] | select(.name == "sauvegarde")) as $c
    | ($t.spec.volumes[] | select(.name == "sqlite-copie") | .configMap.name) as $cm
    | ($c.env[] | select(.name == "SQLITE_BASE") | .value) == $base
      and any($c.volumeMounts[]; .name == $volume and (.mountPath as $m | $base | startswith($m + "/")))
      and ($c.securityContext.runAsUser // $t.spec.securityContext.runAsUser) == $uid
      and $c.securityContext.runAsNonRoot == true
      and $c.securityContext.allowPrivilegeEscalation == false
      and $c.securityContext.readOnlyRootFilesystem == true
      # Un non-root hérité du pod empêcherait un conteneur root de démarrer.
      and all(($t.spec.initContainers // [])[], $t.spec.containers[];
            .securityContext.runAsUser != 0 or $t.spec.securityContext.runAsNonRoot != true
            or .securityContext.runAsNonRoot == false)
      and ($app != "mealie" or $t.spec.securityContext.runAsNonRoot == true)
      and $c.resources.limits.cpu == "1000m"
      and ($c.image | test("^python:.+@sha256:[a-f0-9]{64}$"))
      and $t.metadata.annotations["pre.hook.backup.velero.io/container"] == "sauvegarde"
      and $t.metadata.annotations["pre.hook.backup.velero.io/on-error"] == "Continue"
      and any(.[]; .kind == "ConfigMap" and .metadata.name == $cm and .metadata.namespace == $app
            and .metadata.labels["app.kubernetes.io/name"] == $app)
  ' "$rendu" >/dev/null || fail "rendu: $2"
}
verifier k8s/applications/web/trilium trilium /home/node/trilium-data/document.db trilium-data 1000
verifier k8s/applications/catalog/mealie mealie /app/data/mealie.db data 911
verifier k8s/applications/catalog/trek trek /app/data/travel.db data 1000
verifier k8s/applications/catalog/recos recos /data/recos.db data 65532

echo "SQLITE_COPIE_COMMUNE_TEST=PASS"
