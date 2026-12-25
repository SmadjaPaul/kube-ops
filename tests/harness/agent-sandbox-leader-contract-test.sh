#!/usr/bin/env bash
# PLT-1074 : élection coupée pour agent-sandbox, donc un seul réplica et pas de
# second contrôleur en surplus pendant une mise à jour. Rendu local, aucun accès cluster.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
work="$(mktemp -d "${TMPDIR:-/tmp}/agent-sandbox-leader.XXXXXX")"
trap 'rm -rf "$work"' EXIT
yq -o=json -I=0 '.' "$(bash scripts/lib/render-cache.sh render k8s/infrastructure/controllers/agent-sandbox)" |
  jq -s '.' >"$work/sandbox.json"

dep='.[] | select(.kind == "Deployment")'
# Recreate et Replace=true refusés : le diff côté serveur d'Argo CD échoue sur le rollingUpdate en service.
filter="[$dep] | length == 1 and all(.spec.replicas == 1 and .spec.strategy.type == \"RollingUpdate\"
  and ((.metadata.annotations.\"argocd.argoproj.io/sync-options\" // \"\") | contains(\"Replace=true\") | not)
  and .spec.strategy.rollingUpdate.maxSurge == 0
  and .spec.template.spec.containers[0].args == [\"--leader-elect=false\", \"--extensions\"])"
jq -e "$filter" "$work/sandbox.json" >/dev/null || { echo "AGENT_SANDBOX_LEADER=FAIL" >&2; exit 1; }
for mutation in "($dep | .spec.replicas) = 2" "($dep | .spec.strategy.rollingUpdate.maxSurge) = 1" \
  "($dep | .spec.strategy.type) = \"Recreate\"" "($dep | .metadata.annotations.\"argocd.argoproj.io/sync-options\") = \"Replace=true\"" \
  '(.. | strings | select(. == "--leader-elect=false")) |= "--leader-elect=true"'; do
  jq "$mutation" "$work/sandbox.json" >"$work/mutant.json"
  if jq -e "$filter" "$work/mutant.json" >/dev/null; then
    echo "AGENT_SANDBOX_LEADER=FAIL mutant accepté $mutation" >&2
    exit 1
  fi
done
echo "AGENT_SANDBOX_LEADER=PASS"
