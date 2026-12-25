#!/usr/bin/env bash
# PLT-1074 : élection coupée pour agent-sandbox, donc un seul réplica et jamais
# deux contrôleurs pendant une mise à jour (Recreate, appliqué par Replace=true). Rendu local, aucun accès cluster.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
work="$(mktemp -d "${TMPDIR:-/tmp}/agent-sandbox-leader.XXXXXX")"
trap 'rm -rf "$work"' EXIT
yq -o=json -I=0 '.' "$(bash scripts/lib/render-cache.sh render k8s/infrastructure/controllers/agent-sandbox)" |
  jq -s '.' >"$work/sandbox.json"

dep='.[] | select(.kind == "Deployment")'
filter="[$dep] | length == 1 and all(.spec.replicas == 1 and .spec.strategy == {\"type\": \"Recreate\"}
  and .metadata.annotations.\"argocd.argoproj.io/sync-options\" == \"Replace=true\"
  and .spec.template.spec.containers[0].args == [\"--leader-elect=false\", \"--extensions\"])"
jq -e "$filter" "$work/sandbox.json" >/dev/null || { echo "AGENT_SANDBOX_LEADER=FAIL" >&2; exit 1; }
for mutation in "($dep | .spec.replicas) = 2" "($dep | .spec.strategy.type) = \"RollingUpdate\"" \
  "($dep | .spec.strategy.rollingUpdate) = {maxSurge: 0}" "del($dep | .metadata.annotations)" \
  '(.. | strings | select(. == "--leader-elect=false")) |= "--leader-elect=true"'; do
  jq "$mutation" "$work/sandbox.json" >"$work/mutant.json"
  ! jq -e "$filter" "$work/mutant.json" >/dev/null ||
    { echo "AGENT_SANDBOX_LEADER=FAIL mutant accepté $mutation" >&2; exit 1; }
done
echo "AGENT_SANDBOX_LEADER=PASS"
