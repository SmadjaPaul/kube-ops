#!/usr/bin/env bash
# PLT-1022 : reglages temporaires de la preuve d'isolation (docs/operations/orilue-api.md).
# active  : liste fermee d'objets fictifs, aucune route, CronJob suspendu, mapping reserve au groupe fictif.
# retired : chaque objet de la meme liste est declare absent.
# Statique, sans cluster ni reseau.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
for tool in yq kustomize python3; do
  command -v "$tool" >/dev/null || { echo "ERROR: $tool is required" >&2; exit 2; }
done
tmp="$(mktemp -d "${TMPDIR:-/tmp}/orilue-proof.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
# La PR de retrait met retired.
stage=retired
blueprints=k8s/infrastructure/auth/authentik/extra/blueprints

yq -o=json "$blueprints/apps-orilue-proof.yaml" >"$tmp/proof.json"
yq -o=json "$blueprints/apps-retired.yaml" >"$tmp/retired.json"
kustomize build k8s/applications/platform/orilue | yq eval-all -o=json '[.]' >"$tmp/app.json"
yq -o=json '.spec.managed.roles' k8s/infrastructure/database/pg-shared-homelab/cluster.yaml >"$tmp/roles.json"
# Aucune route ailleurs dans le depot ne vise Orilue.
if grep -rnE 'orilue[a-z-]*\.orilue\.svc|orilue[a-z-]*\.smadja\.dev' k8s; then
  echo "VIOLATION a route or an address names Orilue" >&2
  exit 1
fi
python3 tests/harness/orilue-proof-day-contract.py "$stage" "$tmp"
echo "ORILUE_PROOF_DAY=PASS stage=$stage"
