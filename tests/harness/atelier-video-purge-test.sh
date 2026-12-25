#!/usr/bin/env bash
# PLT-1088 : contrat de la purge à usage unique de la copie de l'essai de restauration de l'atelier.
# Script du Job sur une API en mémoire, bornée par les droits de rbac.yaml.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DIR="$ROOT/k8s/infrastructure/controllers/atelier-video-restore-purge"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
for tool in yq jq; do command -v "$tool" >/dev/null || fail "outil absent : $tool (voir mise.toml)"; done

# Tous les documents, sans tri : un document sans règle ou sans liaison doit être vu par le test.
yq -o=json -I=0 '.' "$DIR/rbac.yaml" | jq -s . >"$tmp/docs.json"
yq -o=json -I=0 '.' "$DIR/job.yaml" >"$tmp/job.json"
# -B et non PYTHONDONTWRITEBYTECODE : -I ignore l'environnement Python.
PURGE_RBAC_JSON="$tmp/docs.json" PURGE_JOB_JSON="$tmp/job.json" \
  python3 -I -B "$ROOT/tests/harness/atelier-video-purge-test.py"

jq '[.[] | select(.kind == "Role" or .kind == "ClusterRole") |
  {kind, ns: .metadata.namespace, rule: .rules[]}]' "$tmp/docs.json" >"$tmp/rbac.json"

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
command -v kustomize >/dev/null 2>&1 || echo "SKIP: kustomize absent, rendu non vérifié" >&2
if command -v kustomize >/dev/null 2>&1; then
  grep -q 'purge.py' < <(kustomize build "$DIR") || fail "ConfigMap du script absente"
  grep -qx -- '- atelier-video-restore-purge' "$ROOT/k8s/infrastructure/controllers/kustomization.yaml" || fail "dossier non importé"
fi
echo "ATELIER_VIDEO_PURGE_TEST=PASS"
