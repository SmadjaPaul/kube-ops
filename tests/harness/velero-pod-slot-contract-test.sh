#!/usr/bin/env bash
# Node plein : un pod de sauvegarde par volume, rejeté en OutOfpods.
# Le node-agent ignore en silence un champ mal placé : on contrôle le rendu.
set -euo pipefail
cd "$(dirname "$0")/../.."
fail() { echo "FAIL: $*" >&2; exit 1; }

# Version dont les sources ont été relues (voir node-agent-config.yaml). Après
# une montée, refaire la lecture avant de changer cette ligne.
verified=v1.18.5

render=$(bash scripts/lib/render-cache.sh render k8s/infrastructure/controllers/velero) || fail "rendu Velero"
agent() { yq -r "select(.kind==\"DaemonSet\" and .metadata.name==\"node-agent\") | .spec.template.spec.containers[0]$1" "$render"; }

image=$(agent .image)
[[ $image == */velero:"$verified" ]] || fail "node-agent en $image, sources relues pour $verified"

name=$(agent '.args[]' | sed -n 's/^--node-agent-configmap=//p')
[[ -n $name ]] || fail "le node-agent ne reçoit pas --node-agent-configmap"
cm() { yq -r "select(.kind==\"ConfigMap\" and .metadata.name==\"$name\") | $1" "$render"; }
keys=$(cm '.data | length')
[[ -n $keys ]] || fail "ConfigMap $name absente du rendu"
[[ $keys == 1 ]] || fail "une seule clé attendue, $keys trouvées"

json=$(cm '.data[]')
jq -e . >/dev/null 2>&1 <<<"$json" || fail "JSON invalide"
jq -e '[paths | select(.[-1] == "prepareQueueLength")] == [["loadConcurrency", "prepareQueueLength"]]
  and .loadConcurrency.prepareQueueLength == 1' >/dev/null <<<"$json" ||
  fail "prepareQueueLength doit valoir 1, sous loadConcurrency seulement"
echo PASS
