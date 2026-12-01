#!/usr/bin/env bash
# PLT-693 : preuve RUNTIME de l'exposition de la clé OPTIO_CREDENTIAL_SECRET.
#
# Optio 0.26.4 écrit `OPTIO_CREDENTIAL_SECRET` (clé propre à une portée espace de
# travail/propriétaire/dépôt) en valeur littérale dans la spécification des pods du
# namespace `optio`, de leurs statefulsets et controllerrevisions : la lire ouvre le
# point d'entrée interne d'Optio, donc un jeton GitHub en écriture sur ce dépôt. Ce script juge l'exposition sans jamais lire ni afficher de valeur, et ne
# lance jamais `get pods -o yaml|json` sur `optio` : le droit se juge avec
# `kubectl auth can-i`, la lecture utile passe par le chemin unique des agents
# (scripts/kubectl-ro.sh), qui rend un JSON nettoyé (scripts/lib/optio-env-strip.jq).
#
# Contrôles : access, identity, rbac-<get|list|watch>-<pods|statefulsets|controllerrevisions>-optio,
# rbac-<get|list>-secrets-optio, rbac-exec-optio, rbac-pods-all, wrapper-refuses-*,
# sanitized-json-rbac-refused (RBAC fermé) ou sanitized-json-no-value et sanitized-json-key-seen.
# Usage : bash scripts/optio/credential-secret-exposure-proof.sh [--cluster homelab|oracle-a1]
# Sortie : CHECK <id> PASS|FAIL|BLOCKED puis EXPOSURE=CLOSED|PARTIAL|OPEN|UNKNOWN.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
cd "$ROOT" || exit 2

cluster=homelab
while [ "$#" -gt 0 ]; do
  case "$1" in
    --cluster) cluster=${2:-}; shift 2 ;;
    --cluster=*) cluster=${1#--cluster=}; shift ;;
    -h|--help) echo "usage: credential-secret-exposure-proof.sh [--cluster homelab|oracle-a1]"; exit 0 ;;
    *) echo "credential-secret-exposure-proof: argument inconnu '$1'" >&2; exit 2 ;;
  esac
done
case "$cluster" in
  homelab) secret=KUBERNETES_AGENT_OPERATOR_KUBECONFIG; user=system:serviceaccount:agent-operator:agent-operator ;;
  oracle-a1) secret=KUBERNETES_AGENT_OPERATOR_KUBECONFIG_ORACLE_A1; user=system:serviceaccount:argocd:agent-operator ;;
  *) echo "credential-secret-exposure-proof: cluster '$cluster' inconnu (homelab|oracle-a1)" >&2; exit 2 ;;
esac

# Verdict : CLOSED seulement si aucun contrôle n'est FAIL ni BLOCKED ; un FAIL donne PARTIAL,
# sinon un BLOCKED donne UNKNOWN. Les identifiants en défaut sont listés dans RESIDUAL.
failed=() unsure=()
pass() { echo "CHECK $1 PASS ${2:-}"; }
fail() { echo "CHECK $1 FAIL ${2:-}"; failed+=("$1"); }
blocked() { echo "CHECK $1 BLOCKED ${2:-}"; unsure+=("$1"); }

work=$(mktemp -d "${TMPDIR:-/tmp}/optio-credential-proof.XXXXXX")
# shellcheck source=../lib/kube-preflight.sh
source "$ROOT/scripts/lib/kube-preflight.sh"
# shellcheck source=../lib/kube-can-i.sh
source "$ROOT/scripts/lib/kube-can-i.sh"
# kube-preflight.sh active `set -e` : un « no » de `kubectl auth can-i` (code 1) arrêterait
# la preuve sans verdict. Chaque contrôle lit lui-même son code de retour.
set +e
trap 'kube_access_cleanup; rm -rf "$work"' EXIT

for tool in kubectl jq; do
  command -v "$tool" >/dev/null 2>&1 || { blocked access "outil '$tool' absent"; echo "EXPOSURE=UNKNOWN"; exit 2; }
done

export KUBE_ACCESS_KUBECONFIG_SECRET=$secret
if ! require_kube_access >"$work/out" 2>"$work/err"; then
  blocked access "préflight : $(tr '\n' ' ' <"$work/err" | cut -c1-200)"
  echo "EXPOSURE=UNKNOWN"
  exit 2
fi
pass access "source=${KUBE_ACCESS_SOURCE:-?}"

who=$(kubectl --request-timeout=15s auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null)
if [ "$who" != "$user" ]; then
  fail identity "identité effective '$who' (attendue : $user)"
  echo "EXPOSURE=UNKNOWN"
  exit 2
fi
pass identity "$who"

# Tout objet qui porte le gabarit des pods : pods, statefulsets, controllerrevisions.
# Tout objet qui porte le gabarit des pods (pods, statefulsets, controllerrevisions) en get,
# list et watch ; les Secrets d'optio (optio-app porte la clé de chiffrement) ; exec dans un pod.
can_i() { # can_i <id> <verbe> <ressource> : PASS si « no »
  local ans
  ans=$(kubectl --request-timeout=15s auth can-i "$2" "$3" -n optio 2>/dev/null | kube_can_i_answer)
  case "$ans" in
    no) pass "$1" "l'identité ne peut pas $2 $3 dans optio" ;;
    yes) fail "$1" "l'identité peut $2 $3 dans optio" ;;
    *) blocked "$1" "réponse illisible" ;;
  esac
  printf '%s' "$ans" >"$work/can-i-$1"
}
for res in pods statefulsets.apps controllerrevisions.apps; do
  for verb in get list watch; do can_i "rbac-$verb-$res-optio" "$verb" "$res"; done
done
for verb in get list; do can_i "rbac-$verb-secrets-optio" "$verb" secrets; done
can_i rbac-exec-optio create pods/exec
list_pods=$(cat "$work/can-i-rbac-list-pods-optio")
rbac_all=$(kubectl --request-timeout=15s auth can-i list pods --all-namespaces 2>/dev/null | kube_can_i_answer)
case "$rbac_all" in
  no) pass rbac-pods-all ;;
  yes) fail rbac-pods-all "l'identité liste les pods de tous les namespaces" ;;
  *) blocked rbac-pods-all "réponse illisible" ;;
esac

refuse_check() { # refuse_check <id> <args...>
  local id=$1 rc=0
  shift
  bash "$ROOT/scripts/kubectl-ro.sh" --cluster "$cluster" "$@" >"$work/out" 2>"$work/err" || rc=$?
  case "$rc" in
    64) pass "$id" ;;
    2) blocked "$id" "accès cluster indisponible (rc=2)" ;;
    *) fail "$id" "rc=$rc (le refus attendu est 64)" ;;
  esac
}
refuse_check wrapper-refuses-yaml get pods -n optio -o yaml
refuse_check wrapper-refuses-jsonpath get pods -n optio -o jsonpath='{.items[*].spec.containers[*].env[*].value}'
refuse_check wrapper-refuses-describe describe pods -n optio
refuse_check wrapper-refuses-sts-yaml get statefulsets.apps -n optio -o yaml
refuse_check wrapper-refuses-revisions-yaml get controllerrevisions -n optio -o yaml
refuse_check wrapper-refuses-all-ns-yaml get pods --all_namespaces -o yaml
refuse_check wrapper-refuses-template get pods -n optio --template '{{.}}'
refuse_check wrapper-refuses-implicit-ns get pods -o yaml

# Lecture nettoyée. RBAC fermé : le refus `Forbidden` est le résultat attendu et vérifié
# comme tel ; une lecture qui passe malgré un `can-i` négatif est une incohérence.
rc=0
bash "$ROOT/scripts/kubectl-ro.sh" --cluster "$cluster" get pods -n optio -o json >"$work/pods.json" 2>"$work/err" || rc=$?
if [ "$list_pods" = no ]; then
  if [ "$rc" != 0 ] && grep -qi 'forbidden' "$work/err"; then
    pass sanitized-json-rbac-refused "lecture des pods d'optio refusée par RBAC (Forbidden), aucune spécification lue"
  elif [ "$rc" = 0 ]; then
    fail sanitized-json-rbac-refused "lecture acceptée alors que can-i répond no"
  else
    blocked sanitized-json-rbac-refused "lecture impossible sans refus RBAC (rc=$rc)"
  fi
elif [ "$rc" != 0 ]; then
  blocked sanitized-json-no-value "lecture JSON impossible (rc=$rc)"
  blocked sanitized-json-key-seen "lecture JSON impossible (rc=$rc)"
else
  values=$(jq '[.. | objects | select(has("env")) | .env | arrays | .[] | objects | select(has("value"))] | length' "$work/pods.json" 2>/dev/null)
  named=$(jq '[.items[]? | select(.metadata.namespace == "optio") | .spec.containers[]?.env[]? | select(.name == "OPTIO_CREDENTIAL_SECRET")] | length' "$work/pods.json" 2>/dev/null)
  case "$values" in
    0) pass sanitized-json-no-value "aucune valeur d'environnement dans le namespace optio" ;;
    "") fail sanitized-json-no-value "sortie JSON illisible" ;;
    *) fail sanitized-json-no-value "$values valeur(s) encore présente(s)" ;;
  esac
  case "$named" in
    "") blocked sanitized-json-key-seen "sortie JSON illisible" ;;
    0) blocked sanitized-json-key-seen "aucun pod ne porte OPTIO_CREDENTIAL_SECRET : rien à prouver" ;;
    *) pass sanitized-json-key-seen "$named pod(s) portant la variable, valeur absente" ;;
  esac
fi

if [ "${#failed[@]}" -gt 0 ]; then
  echo "EXPOSURE=PARTIAL"; echo "RESIDUAL=${failed[*]}"; exit 1
elif [ "${#unsure[@]}" -gt 0 ]; then
  echo "EXPOSURE=UNKNOWN"; echo "RESIDUAL=${unsure[*]}"; exit 2
fi
echo "EXPOSURE=CLOSED"; echo "RESIDUAL=none"; exit 0
