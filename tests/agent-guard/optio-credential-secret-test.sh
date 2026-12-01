#!/usr/bin/env bash
# PLT-693 : la clé OPTIO_CREDENTIAL_SECRET ne doit pas sortir du chemin de lecture.
#
# Optio 0.26.4 écrit cette clé en valeur littérale dans la spécification de ses pods
# (namespace optio, POD_ENV_KEYS) : la lire donne le secret qui ouvre le point d'entrée
# interne d'Optio et donc un jeton GitHub en écriture sur le dépôt du pod.
#
# Le chemin de lecture des agents est scripts/kubectl-ro.sh (chemin unique). Ce chemin ne
# retourne plus aucune valeur d'environnement du namespace optio : le filtre jq
# scripts/lib/optio-env-strip.jq retire les valeurs, les noms et les références (valueFrom)
# restent lisibles.
#
# Statique : aucun accès cluster, aucun réseau, aucune écriture dans le dépôt.
# Usage : bash tests/agent-guard/optio-credential-secret-test.sh
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$ROOT"
RO=scripts/kubectl-ro.sh
FILTER=scripts/lib/optio-env-strip.jq
DOC=docs/operations/optio-credential-secret.md
PROOF=scripts/optio/credential-secret-exposure-proof.sh
fails=0
ok() { echo "ok   $*"; }
ko() { echo "FAIL $*" >&2; fails=$((fails + 1)); }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else ko "$d"; fi; }

# Le mode plan évite tout accès cluster : la commande acceptée est affichée, les refus
# restent des refus (le plan ne passe jamais après un refus).
plan() { KUBECTL_RO_PLAN=1 bash "$RO" "$@" 2>&1; }
refused() { # refused DESC ARGS... : doit sortir 64
  local d=$1 rc=0
  shift
  plan "$@" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 64 ] && ok "refusé : $d" || ko "accepté : $d (rc=$rc)"
}
accepted() { # accepted DESC MOTIF ARGS...
  local d=$1 pat=$2 out rc=0
  shift 2
  out=$(plan "$@") || rc=$?
  if [ "$rc" != 0 ]; then ko "$d (rc=$rc)"; return; fi
  grep -qE -- "$pat" <<<"$out" && ok "$d" || ko "$d => ${out:-vide}"
}

# 1. Les sorties qui peuvent porter une valeur sont refusées dans le namespace optio.
refused "get pods -n optio -o yaml" get pods -n optio -o yaml
refused "get pods -n optio -o jsonpath" get pods -n optio -o jsonpath='{.items[*].spec.containers[*].env[*].value}'
refused "get pod/optio-agent-0 -n optio -o yaml" get pod/optio-agent-0 -n optio -o yaml
refused "get statefulsets -n optio -o yaml" get statefulsets -n optio -o yaml
refused "get pods -A -o yaml" get pods -A -o yaml
refused "get statefulsets --all-namespaces -o jsonpath" get statefulsets --all-namespaces -o jsonpath='{.items[*].spec.template.spec.containers[*].env[*].value}'
refused "describe pods -n optio" describe pods -n optio
refused "describe statefulset -n optio" describe statefulset -n optio

# 2. Les sorties sûres passent, et la sortie JSON du namespace optio est nettoyée.
accepted "table : pods -n optio" '^KUBECTL_RO_PLAN=kubectl .*get pods -n optio$' get pods -n optio
accepted "table : pods -A" '^KUBECTL_RO_PLAN=kubectl .*get pods -A$' get pods -A
accepted "JSON nettoyé : pods -n optio" 'jq -f .*optio-env-strip\.jq' get pods -n optio -o json
accepted "JSON nettoyé : pods -A" 'jq -f .*optio-env-strip\.jq' get pods -A -o json

# 3. Le filtre retire la valeur, garde le nom et la référence, et ne touche que optio.
tmp=$(mktemp -d "${TMPDIR:-/tmp}/optio-credential-secret.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/pods.json" <<'JSON'
{"items":[
 {"metadata":{"namespace":"optio","name":"optio-agent-0"},"spec":{"containers":[{"name":"agent","env":[
     {"name":"OPTIO_CREDENTIAL_SECRET","value":"fake-literal-value"},
     {"name":"OPTIO_GIT_CREDENTIAL_URL","value":"fake-credential-url"},
     {"name":"FROM_SECRET","valueFrom":{"secretKeyRef":{"name":"optio-github-app","key":"private-key"}}}]}]}},
 {"metadata":{"namespace":"media","name":"media-0"},"spec":{"containers":[{"name":"app","env":[{"name":"TOKEN","value":"value-of-another-namespace"}]}]}}
]}
JSON
check "filtre jq présent" test -f "$FILTER"
if [ -f "$FILTER" ]; then
  filtered=$(jq -f "$FILTER" "$tmp/pods.json")
  ! grep -q 'fake-literal-value' <<<"$filtered" && ok "valeur du namespace optio retirée" || ko "valeur du namespace optio encore présente"
  grep -q 'value-of-another-namespace' <<<"$filtered" && ok "autre namespace non touché" || ko "filtre trop large : autre namespace modifié"
  jq -e '[.items[] | select(.metadata.namespace == "optio") | .spec.containers[].env[] | select(.name == "OPTIO_CREDENTIAL_SECRET")] | length == 1' <<<"$filtered" >/dev/null && ok "nom de la variable conservé" || ko "nom de la variable perdu"
  jq -e '[.items[] | select(.metadata.namespace == "optio") | .spec.containers[].env[] | select(.name == "OPTIO_CREDENTIAL_SECRET") | has("value")] | all(. == false)' <<<"$filtered" >/dev/null && ok "valeur absente après filtrage" || ko "valeur encore présente après filtrage"
  jq -e '[.items[] | select(.metadata.namespace == "optio") | .spec.containers[].env[] | select(.name == "FROM_SECRET") | .valueFrom.secretKeyRef.name] == ["optio-github-app"]' <<<"$filtered" >/dev/null && ok "référence de Secret conservée" || ko "référence de Secret perdue"
else
  ko "filtre jq absent : contrôles de filtrage non joués"
fi

# 4. La décision est consignée : qui lit, ce qui reste ouvert, la rotation.
check "runbook de l'exposition" test -f "$DOC"
for frag in "OPTIO_CREDENTIAL_SECRET" "agent-operator" "OPTIO_ENCRYPTION_KEY" "rotation" "can-i"; do
  grep -qiF "$frag" "$DOC" && ok "runbook : '$frag' consigné" || ko "runbook : '$frag' absent"
done
check "preuve d'exposition" test -f "$PROOF"
grep -q 'can-i' "$PROOF" && ok "preuve : can-i présent" || ko "preuve : can-i absent"
grep -q 'optio-env-strip.jq' "$PROOF" && ok "preuve : filtre nettoyé" || ko "preuve : filtre nettoyé absent"

# 5. Le risque résiduel est explicite : le droit RBAC cluster-wide existe encore.
grep -q 'name: view' k8s/infrastructure/security/agent-operator/rbac.yaml && ok "rbac : rôle view cluster-wide présent (risque résiduel documenté)" || ko "rbac : rôle view cluster-wide absent"
grep -q 'agent-operator-view' k8s/infrastructure/security/agent-operator/rbac.yaml && ok "rbac : ClusterRoleBinding view de l'identité agent" || ko "rbac : ClusterRoleBinding view absent"

# 6. Syntaxe
check "syntaxe kubectl-ro.sh" bash -n "$RO"
check "syntaxe de la preuve" bash -n "$PROOF"

if [ "$fails" -gt 0 ]; then echo "OPTIO_CREDENTIAL_SECRET_TEST=FAIL ($fails)"; exit 1; fi
echo "OPTIO_CREDENTIAL_SECRET_TEST=PASS"
