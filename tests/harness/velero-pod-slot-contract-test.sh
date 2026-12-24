#!/usr/bin/env bash
# Node plein : un pod de sauvegarde par volume, rejeté en OutOfpods.
set -euo pipefail
cd "$(dirname "$0")/../.."
v=k8s/infrastructure/controllers/velero
fail() { echo "FAIL: $*" >&2; exit 1; }

grep -q '^  - node-agent-config.yaml$' "$v/kustomization.yaml" || fail "ConfigMap du node-agent non rendue"
name=$(yq -r '.metadata.name' "$v/node-agent-config.yaml")
yq -r '.nodeAgent.extraArgs[]' "$v/values.yaml" | grep -qx -- "--node-agent-configmap=$name" ||
  fail "le node-agent ne lit pas $name"
# Velero refuse une ConfigMap à plus d'une clé.
[[ $(yq -r '.data | length' "$v/node-agent-config.yaml") == 1 ]] || fail "une seule clé attendue"
[[ $(yq -r '.data["config.json"]' "$v/node-agent-config.yaml" | jq .loadConcurrency.prepareQueueLength) == 1 ]] ||
  fail "prepareQueueLength doit valoir 1"
echo PASS
