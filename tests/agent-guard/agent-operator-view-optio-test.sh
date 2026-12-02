#!/usr/bin/env bash
# PLT-693 : l'identité agent-operator lit `view` namespace par namespace, SAUF optio.
#
# Optio 0.26.4 écrit OPTIO_CREDENTIAL_SECRET en valeur littérale dans la spécification de
# ses pods, statefulsets et controllerrevisions (namespace optio). Le ClusterRoleBinding
# `view` cluster-wide est remplacé par une GeneratingPolicy Kyverno qui crée un
# RoleBinding `view` dans chaque namespace sauf optio.
#
# Statique : kyverno CLI (mise.toml, même version que le chart), aucun cluster.
# Usage : bash tests/agent-guard/agent-operator-view-optio-test.sh
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$ROOT"
DIR=k8s/infrastructure/security/agent-operator
POL=$DIR/view-per-namespace.yaml
fails=0
ok() { echo "ok   $*"; }
ko() { echo "FAIL $*" >&2; fails=$((fails + 1)); }

# 1. Plus aucun lien cluster-wide vers `view` pour agent-operator (homelab).
crb=$(yq -N 'select(.kind == "ClusterRoleBinding" and .roleRef.name == "view") | .metadata.name' "$DIR/rbac.yaml")
[ -z "$crb" ] && ok "aucun ClusterRoleBinding view dans rbac.yaml" || ko "ClusterRoleBinding view encore présent : $crb"
grep -qx '  - view-per-namespace.yaml' "$DIR/kustomization.yaml" && ok "kustomization importe view-per-namespace.yaml" || ko "view-per-namespace.yaml non importé"
grep -qx '  - view-kyverno-excluded.yaml' "$DIR/kustomization.yaml" && ok "kustomization importe view-kyverno-excluded.yaml" || ko "view-kyverno-excluded.yaml non importé"

# 2. Le contrôleur d'arrière-plan peut lire ce qu'il synchronise (agrégation Kyverno).
[ "$(yq -N 'select(.kind == "ClusterRole") | .metadata.labels["rbac.kyverno.io/aggregate-to-background-controller"]' "$POL")" = true ] &&
  ok "ClusterRole agrégé au background-controller" || ko "agrégation au background-controller absente"
[ "$(yq -N -o=json -I=0 'select(.kind == "ClusterRole") | .rules' "$POL")" = '[{"apiGroups":["rbac.authorization.k8s.io"],"resources":["rolebindings"],"verbs":["get","list","watch"]}]' ] &&
  ok "ClusterRole agrégé : lecture des rolebindings seulement" || ko "ClusterRole agrégé trop large ou différent"

# 3. Génération : RoleBinding view pour un namespace ordinaire, rien pour optio.
command -v kyverno >/dev/null 2>&1 || { ko "kyverno CLI absent (mise install)"; echo "AGENT_OPERATOR_VIEW_OPTIO_TEST=FAIL"; exit 1; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/agent-operator-view.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
gen() { # gen NAMESPACE -> sortie de kyverno apply
  printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n' "$1" >"$tmp/ns.yaml"
  kyverno apply "$POL" --resource "$tmp/ns.yaml" 2>&1
}
out=$(gen media)
grep -q 'kind: RoleBinding' <<<"$out" && grep -q 'namespace: media' <<<"$out" && grep -qE '^\s+name: view$' <<<"$out" &&
  grep -qE '^\s+namespace: agent-operator$' <<<"$out" && ok "media : RoleBinding view généré pour agent-operator" || ko "media : génération inattendue : $out"
out=$(gen optio)
grep -q 'kind: RoleBinding' <<<"$out" && ko "optio : un RoleBinding est généré" || ok "optio : aucun RoleBinding"
for ns in kube-public kube-node-lease; do
  out=$(gen "$ns")
  grep -q 'kind: RoleBinding' <<<"$out" && ko "$ns : généré par Kyverno" || ok "$ns : hors génération Kyverno"
  [ -z "$(yq -N "select(.kind == \"RoleBinding\" and .metadata.namespace == \"$ns\") | .metadata.name" "$POL" "$DIR/view-kyverno-excluded.yaml" | grep -v '^$')" ] &&
    ok "$ns : aucun RoleBinding (hors destinations du projet Argo infrastructure)" || ko "$ns : RoleBinding présent"
  grep -q "EXCLUDED_NAMESPACES=.* $ns " scripts/kro-each-ns.sh && ok "$ns : exclu de kro-each-ns.sh" || ko "$ns : lu par kro-each-ns.sh sans view"
done
for ns in kube-system kyverno; do
  out=$(gen "$ns")
  grep -q 'kind: RoleBinding' <<<"$out" && ko "$ns : généré par Kyverno (doublon du statique)" || ok "$ns : hors génération Kyverno"
  [ "$(yq -N "select(.kind == \"RoleBinding\" and .metadata.namespace == \"$ns\") | [.roleRef.name, .subjects[0].name, .subjects[0].namespace] | join(\"/\")" "$DIR/view-kyverno-excluded.yaml" | grep -v '^$')" = "view/agent-operator/agent-operator" ] &&
    ok "$ns : RoleBinding view statique" || ko "$ns : RoleBinding view statique absent"
done
[ -z "$(yq -N 'select(.kind == "RoleBinding" and .metadata.namespace == "optio") | .metadata.name' "$POL" "$DIR/view-kyverno-excluded.yaml" | grep -v '^$')" ] && ok "aucun RoleBinding statique dans optio" || ko "RoleBinding statique dans optio"
grep -qF 'can yes list pods -n "$ns"' scripts/agent-operator-token.sh && grep -qF 'optio|kube-public|kube-node-lease) can no list pods -n "$ns"' scripts/agent-operator-token.sh && ok "token --verify : couverture view de chaque namespace actif" || ko "token --verify sans preuve de couverture"
out=$(gen agent-operator)
grep -q 'namespace: agent-operator' <<<"$out" && ok "autres namespaces couverts (agent-operator)" || ko "agent-operator : rien de généré"

# 4. Preuve de périmètre (--verify) : refus attendus sur optio.
for c in "can no get pods -n optio" "can no get statefulsets.apps -n optio" "can no get controllerrevisions.apps -n optio" "can no list pods --all-namespaces"; do
  grep -qF "  $c" scripts/agent-operator-token.sh && ok "token --verify : $c" || ko "token --verify sans '$c'"
done

if [ "$fails" -gt 0 ]; then echo "AGENT_OPERATOR_VIEW_OPTIO_TEST=FAIL ($fails)"; exit 1; fi
echo "AGENT_OPERATOR_VIEW_OPTIO_TEST=PASS"
