#!/usr/bin/env bash
# PLT-1088 : contrat de la purge à usage unique de la copie de l'essai de restauration de l'atelier.
# Script du Job sur une API en mémoire, bornée par les droits de rbac.yaml.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DIR="$ROOT/k8s/infrastructure/controllers/atelier-video-restore-purge"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

yq -o=json -I=0 'select(.kind == "Role" or .kind == "ClusterRole") |
  {"kind": .kind, "ns": .metadata.namespace, "rule": .rules[]}' "$DIR/rbac.yaml" | jq -s . >"$tmp/rbac.json"
PURGE_RBAC_JSON="$tmp/rbac.json" PYTHONDONTWRITEBYTECODE=1 python3 -I "$ROOT/tests/harness/atelier-video-purge-test.py"

# Jamais de droit large : que des objets nommés, ni joker ni verbe de masse.
jq -e 'all(.[]; (.rule.resourceNames | length) > 0 and
  all(.rule.verbs[]; . == "get" or . == "delete" or . == "patch") and
  ([.rule.apiGroups[], .rule.resources[], .rule.resourceNames[]] | index("*") | not))' "$tmp/rbac.json" >/dev/null ||
  fail "RBAC de la purge : droit non borné"
[ "$(jq -c '[.[] | select(.rule.verbs != ["get"]) | .ns // "cluster"] | unique' "$tmp/rbac.json")" = '["cluster","restore-atelier-video"]' ] ||
  fail "RBAC de la purge : écriture hors de l'îlot"
[ "$(yq -r '.spec.backoffLimit' "$DIR/job.yaml")" = 0 ] || fail "backoffLimit 0 attendu"
[ "$(yq -r '.spec.ttlSecondsAfterFinished' "$DIR/job.yaml")" = null ] || fail "pas de ttlSecondsAfterFinished"
[ "$(yq -o=json -I=0 'select(.kind == "CiliumNetworkPolicy") | .spec.egress' "$DIR/networkpolicy.yaml")" = '[{"toEntities":["kube-apiserver"]}]' ] ||
  fail "sortie réseau : API Kubernetes seule"
if command -v kustomize >/dev/null 2>&1; then
  grep -q 'purge.py' < <(kustomize build "$DIR") || fail "ConfigMap du script absente"
  grep -qx -- '- atelier-video-restore-purge' "$ROOT/k8s/infrastructure/controllers/kustomization.yaml" || fail "dossier non importé"
fi
echo "ATELIER_VIDEO_PURGE_TEST=PASS"
