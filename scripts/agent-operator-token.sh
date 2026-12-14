#!/usr/bin/env bash
# Provisioning et contrôle du kubeconfig de l'identité agent-operator (PLT-237).
#
# Usage (Mac natif, Doppler authentifié, accès opérateur canonique) :
#   bash scripts/agent-operator-token.sh --check-cluster   préconditions RECONCILED, aucune écriture
#   bash scripts/agent-operator-token.sh --provision       émet le jeton, l'écrit dans Doppler, vérifie
#   bash scripts/agent-operator-token.sh --verify          relit la copie Doppler et prouve le périmètre
#
# --provision :
#   1. accès opérateur via scripts/lib/kube-preflight.sh (copie canonique) ;
#   2. vérifie que Argo a réconcilié SA, ClusterRoles, RoleBindings (scope.tsv)
#      et la policy agent-operator-guard ;
#   3. TokenRequest (kubectl create token, durée AGENT_TOKEN_DURATION, 24h par
#      défaut et au plus 24h) vers un fichier 0600 d'un dossier temporaire supprimé à la sortie ;
#   4. kubeconfig agent : même serveur et même CA que la copie opérateur, jeton
#      écrit par python depuis le fichier (jamais en argument ni à l'écran) ;
#   5. contrôles avec ce kubeconfig (whoami + can-i, voir --verify) ;
#   6. écriture Doppler infrastructure/prd par scripts/doppler-safe.sh set :
#      KUBERNETES_AGENT_OPERATOR_KUBECONFIG puis
#      KUBERNETES_AGENT_OPERATOR_KUBECONFIG_SHA256 (empreinte calculée comme
#      kube-preflight.sh) ;
#   7. --verify sur la copie relue depuis Doppler.
# Sortie : uniquement des statuts, l'empreinte tronquée et la date d'expiration.
#
# Émission à la demande (Paul ou agent admin du Mac, D-2026-12-07-06) : pas de renouvellement quotidien.
# kubectl-ro.sh refuse (exit 2, plus de repli opérateur depuis PLT-420) si le jeton est expiré
# (docs/operations/agent-operator-token-renewal.md). Révocation immédiate :
# supprimer le ServiceAccount (rollback PLT-237) invalide tous ses jetons.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
SCOPE=$ROOT/k8s/infrastructure/security/agent-operator/scope.tsv
NS=agent-operator
SA=agent-operator
AGENT_USER=system:serviceaccount:$NS:$SA
SECRET=KUBERNETES_AGENT_OPERATOR_KUBECONFIG
# PLT-312 (M5): short-lived token, 24 h maximum (was 720 h). Issued on demand with --provision.
DURATION=${AGENT_TOKEN_DURATION:-24h}

die() { echo "agent-operator-token: $1" >&2; exit "${2:-1}"; }
mode=${1:-}
case "$mode" in --check-cluster|--provision|--verify) ;; *) die "usage : --check-cluster | --provision | --verify" 64 ;; esac
[[ "$DURATION" =~ ^[0-9]{1,2}h$ ]] && [ "${DURATION%h}" -ge 1 ] && [ "${DURATION%h}" -le 24 ] ||
  die "AGENT_TOKEN_DURATION invalide : 1h à 24h (ex. 24h), le jeton agent est de courte durée" 64

admitted=$(grep -vE '^#|^$' "$SCOPE" | cut -f1)

# --verify : preuves de périmètre avec le KUBECONFIG courant (identité agent).
# Ne lit aucun Secret : can-i interroge seulement l'autorisation.
verify_agent() {
  local who fails=0 ns
  who=$(kubectl --request-timeout=15s auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null)
  if [ "$who" = "$AGENT_USER" ]; then echo "CHECK whoami=$who PASS"; else echo "CHECK whoami='$who' FAIL"; fails=1; fi
  can() { # can ATTENDU VERBE RESSOURCE [args...]
    local want=$1 got
    shift
    got=$(kubectl --request-timeout=15s auth can-i "$@" 2>/dev/null)
    if [ "$got" = "$want" ]; then echo "CHECK can-i $* = $got PASS"; else echo "CHECK can-i $* = '$got' (attendu $want) FAIL"; fails=1; fi
  }
  can no get secrets --all-namespaces
  can no list secrets -n media
  can no get secrets -n "$NS"
  can no patch deployments -n auth
  can no delete pods -n auth
  can no patch deployments -n matrix
  can no delete persistentvolumeclaims -n media
  can no delete persistentvolumes
  can no create rolebindings -n media
  can no create clusterrolebindings
  can no create serviceaccounts --subresource=token -n media
  can no create pods --subresource=exec -n media
  can no patch ciliumnetworkpolicies.cilium.io -n media
  can no patch httproutes.gateway.networking.k8s.io -n media
  can no delete validatingadmissionpolicies.admissionregistration.k8s.io
  can no patch deployments -n immich
  can no patch deployments --subresource=scale -n media
  can no impersonate users
  # PLT-693 : view par namespace (RoleBindings générés par Kyverno), optio exclu :
  # plus de lecture cluster-wide des ressources namespacées de `view`.
  can yes get deployments -n media
  can yes get pods -n kube-system
  can no list pods --all-namespaces
  can no get pods -n optio
  can no get statefulsets.apps -n optio
  can no get controllerrevisions.apps -n optio
  # Couverture : chaque namespace actif lu par scripts/kro-each-ns.sh a view (sinon il
  # échoue en nommant le namespace) ; optio, kube-public et kube-node-lease n'en ont pas.
  for ns in $(kubectl --request-timeout=15s get namespaces -o jsonpath='{range .items[?(@.status.phase=="Active")]}{.metadata.name}{" "}{end}' 2>/dev/null); do
    case "$ns" in
      optio|kube-public|kube-node-lease) can no list pods -n "$ns" ;;
      *) can yes list pods -n "$ns" ;;
    esac
  done
  for ns in $admitted; do
    can yes patch deployments -n "$ns"
  done
  # Proxy de lecture Prometheus/Loki (rôle agent-operator-monitoring-query) :
  # get oui sur les deux services nommés, tout le reste non.
  can yes get services/kube-prometheus-stack-prometheus:9090 --subresource=proxy -n monitoring
  can yes get services/loki-gateway:80 --subresource=proxy -n monitoring
  can no create services/kube-prometheus-stack-prometheus:9090 --subresource=proxy -n monitoring
  can no update services/kube-prometheus-stack-prometheus:9090 --subresource=proxy -n monitoring
  can no patch services/kube-prometheus-stack-prometheus:9090 --subresource=proxy -n monitoring
  can no delete services/kube-prometheus-stack-prometheus:9090 --subresource=proxy -n monitoring
  can no create services/loki-gateway:80 --subresource=proxy -n monitoring
  can no get services/kube-prometheus-stack-grafana:80 --subresource=proxy -n monitoring
  can no get services/kube-prometheus-stack-prometheus:9090 --subresource=proxy -n media
  can no get secrets -n monitoring
  can yes delete pods -n media
  can yes patch cronjobs -n media
  # PRD-88 : port-forward du relais Hubble (kube-system seul ; la garde borne au pod
  # hubble-relay, invisible de can-i) et Jobs manuels des CronJobs de cronjob-run.tsv.
  can yes create pods --subresource=portforward -n kube-system
  can no create pods --subresource=portforward -n media
  can no create pods --subresource=portforward -n monitoring
  can no create pods --subresource=exec -n kube-system
  can no get secrets -n kube-system
  can yes create jobs -n home-assistant
  can yes create jobs -n music-assistant
  can no delete jobs -n home-assistant
  can no patch cronjobs -n home-assistant
  can no patch deployments -n home-assistant
  can no create cronjobs -n music-assistant
  can no get secrets -n home-assistant
  can no get secrets -n music-assistant
  # can-i ne voit ni la garde d'admission (CONNECT sur le proxy) ni la réponse :
  # lecture réelle d'une requête sans effet, puis POST refusé par le RBAC.
  local prom="/api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/query?query=vector%281%29"
  if response=$(kubectl --request-timeout=15s get --raw "$prom" 2>/dev/null); then
    if [[ "$response" == *'"status":"success"'* ]]; then
      echo "CHECK get --raw proxy Prometheus répond PASS"
    else
      echo "CHECK get --raw proxy Prometheus ne répond pas (RBAC, garde d'admission ou service) FAIL"; fails=1
    fi
  else
    echo "CHECK get --raw proxy Prometheus ne répond pas (RBAC, garde d'admission ou service) FAIL"; fails=1
  fi
  if out=$(echo '{}' | kubectl --request-timeout=15s create --raw "$prom" -f - 2>&1); then
    echo "CHECK POST proxy Prometheus accepté FAIL"; fails=1
  elif grep -qi 'forbidden' <<<"$out"; then
    echo "CHECK POST proxy Prometheus refusé PASS"
  else
    echo "CHECK POST proxy Prometheus : échec sans refus d'autorisation FAIL"; fails=1
  fi
  # can-i ne prouve pas l'admission : création en dry-run serveur (aucun effet)
  # d'un Deployment qui référence un Secret ; la policy doit la refuser.
  local probe out
  probe='{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"agent-operator-guard-probe","namespace":"media"},"spec":{"selector":{"matchLabels":{"app":"probe"}},"template":{"metadata":{"labels":{"app":"probe"}},"spec":{"containers":[{"name":"c","image":"registry.k8s.io/pause:3.10","envFrom":[{"secretRef":{"name":"agent-operator-guard-probe"}}]}]}}}}'
  if out=$(kubectl --request-timeout=15s create --dry-run=server -o name -f - <<<"$probe" 2>&1); then
    echo "CHECK admission dry-run accepté : agent-operator-guard n'applique pas Deny FAIL"; fails=1
  elif grep -q "ValidatingAdmissionPolicy 'agent-operator-guard' with binding 'agent-operator-guard' denied request" <<<"$out"; then
    echo "CHECK admission dry-run (Deployment + secretRef) refusé par agent-operator-guard PASS"
  else
    echo "CHECK admission dry-run refusé pour une autre raison (RBAC, API) : enforcement non prouvé FAIL"; fails=1
  fi
  return "$fails"
}

if [ "$mode" = --verify ]; then
  unset KUBECONFIG KUBE_ACCESS_CANONICALIZED KUBE_ACCESS_BOOTSTRAP KUBE_ACCESS_SOURCE KUBE_ACCESS_TMPDIR
  export KUBERC=off KUBE_ACCESS_KUBECONFIG_SECRET=$SECRET
  # shellcheck source=lib/kube-preflight.sh
  source "$HERE/lib/kube-preflight.sh"
  set +e
  require_kube_access >/dev/null 2>"${TMPDIR:-/tmp}/agent-operator-verify.$$" || {
    grep -E '^(KUBE_ACCESS|REASON|NEXT_ACTION)=' "${TMPDIR:-/tmp}/agent-operator-verify.$$" >&2
    rm -f "${TMPDIR:-/tmp}/agent-operator-verify.$$"
    die "copie Doppler $SECRET inutilisable" 2
  }
  rm -f "${TMPDIR:-/tmp}/agent-operator-verify.$$"
  echo "KUBE_ACCESS=PASS source=${KUBE_ACCESS_SOURCE:-?}"
  if verify_agent; then echo "AGENT_OPERATOR_VERIFY=PASS"; exit 0; fi
  echo "AGENT_OPERATOR_VERIFY=FAIL"; exit 1
fi

# --- accès opérateur canonique
unset KUBECONFIG KUBE_ACCESS_CANONICALIZED KUBE_ACCESS_BOOTSTRAP KUBE_ACCESS_SOURCE KUBE_ACCESS_TMPDIR KUBE_ACCESS_KUBECONFIG_SECRET
export KUBERC=off
# shellcheck source=lib/kube-preflight.sh
source "$HERE/lib/kube-preflight.sh"
set +e
umask 077
require_kube_access >/dev/null || die "accès opérateur indisponible (just kube-access-check)" 2
work=$(mktemp -d "${TMPDIR:-/tmp}/agent-operator-token.XXXXXX")
trap 'rm -rf -- "$work"; kube_access_cleanup' EXIT

# --- préconditions : objets réconciliés par Argo
pre=0
check_obj() {
  if kubectl --request-timeout=15s get "$@" -o name >/dev/null 2>&1; then echo "PRE $* PASS"; else echo "PRE $* FAIL"; pre=1; fi
}
check_obj serviceaccount/$SA -n $NS
check_obj clusterrole/agent-operator-cluster-read
check_obj clusterrole/agent-operator-workload
check_obj generatingpolicies.policies.kyverno.io/agent-operator-view-per-namespace
check_obj clusterrolebinding/agent-operator-cluster-read
check_obj validatingadmissionpolicy/agent-operator-guard
check_obj validatingadmissionpolicybinding/agent-operator-guard
for ns in $admitted; do check_obj rolebinding/agent-operator-workload -n "$ns"; done
binding=$(kubectl --request-timeout=15s get validatingadmissionpolicybinding agent-operator-guard \
  -o jsonpath='{.spec.policyName}|{.spec.validationActions}|{.spec.matchResources}' 2>/dev/null)
IFS='|' read -r b_policy b_actions b_match <<<"$binding"
if [ "$b_policy" = agent-operator-guard ] && [[ "$b_actions" == *Deny* ]] && [ -z "$b_match" ]; then
  echo "PRE binding policyName=$b_policy validationActions=$b_actions matchResources=(toutes) PASS"
else
  echo "PRE binding policyName='$b_policy' validationActions='$b_actions' matchResources='$b_match' FAIL (Deny sans restriction attendu)"
  pre=1
fi
# Synced/Healthy sur une révision qui contient les manifestes PLT-237.
git -C "$ROOT" fetch -q origin main 2>/dev/null || echo "ARGO git fetch impossible : contrôle sur l'historique local"
# Les manifestes à la révision Argo doivent être identiques à ceux de cette
# copie de travail (même policy, même RBAC, mêmes RoleBindings).
for pair in infra-security:k8s/infrastructure/security/agent-operator \
  app-agent-operator-access:k8s/applications/platform/agent-operator-access; do
  app=${pair%%:*}
  path=${pair#*:}
  st=$(kubectl --request-timeout=15s get application "$app" -n argocd \
    -o jsonpath='{.status.sync.status}/{.status.health.status}/{.status.sync.revision}' 2>/dev/null)
  rev=${st##*/}
  if [[ "$st" != Synced/Healthy/* ]]; then
    echo "ARGO $app '$st' FAIL (Synced/Healthy attendu)"; pre=1
  elif [[ ! "$rev" =~ ^[0-9a-f]{40}$ ]] || ! git -C "$ROOT" cat-file -e "$rev:$path" 2>/dev/null; then
    echo "ARGO $app $st FAIL (révision sans $path)"; pre=1
  elif ! git -C "$ROOT" diff --quiet "$rev" -- "$path" 2>/dev/null; then
    echo "ARGO $app $st FAIL ($path diffère de cette copie de travail : mettre la copie à jour ou attendre la réconciliation)"; pre=1
  else
    echo "ARGO $app $st PASS"
  fi
done
[ "$pre" = 0 ] || die "préconditions non réunies : attendre la réconciliation Argo (aucun jeton émis)" 3
[ "$mode" = --check-cluster ] && { echo "AGENT_OPERATOR_CLUSTER=PASS"; exit 0; }

# --- jeton et kubeconfig agent (aucune valeur affichée)
kubectl --request-timeout=30s create token "$SA" -n "$NS" --duration="$DURATION" >"$work/token" 2>/dev/null ||
  die "TokenRequest refusé" 4
[ -s "$work/token" ] || die "jeton vide" 4
kubectl config view --raw --minify -o json >"$work/op.json" 2>/dev/null || die "lecture de la copie opérateur impossible" 4
python3 -I - "$work/op.json" "$work/token" "$work/kubeconfig" <<'PY' || die "construction du kubeconfig impossible" 4
import json, sys
op = json.load(open(sys.argv[1]))
token = open(sys.argv[2]).read().strip()
cluster = op["clusters"][0]["cluster"]
if "certificate-authority-data" not in cluster or cluster.get("insecure-skip-tls-verify"):
    sys.exit("CA absente ou TLS non vérifié dans la copie opérateur")
cfg = {
    "apiVersion": "v1", "kind": "Config",
    "clusters": [{"name": "homelab", "cluster": {"server": cluster["server"],
                  "certificate-authority-data": cluster["certificate-authority-data"]}}],
    "users": [{"name": "agent-operator", "user": {"token": token}}],
    "contexts": [{"name": "agent-operator", "context": {"cluster": "homelab", "user": "agent-operator"}}],
    "current-context": "agent-operator",
}
with open(sys.argv[3], "w") as f:
    json.dump(cfg, f)
PY
chmod 600 "$work/kubeconfig"
expires=$(python3 -I - "$work/token" <<'PY'
import base64, json, sys, datetime
p = open(sys.argv[1]).read().strip().split(".")[1]
exp = json.loads(base64.urlsafe_b64decode(p + "=" * (-len(p) % 4)))["exp"]
print(datetime.datetime.fromtimestamp(exp, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)
rm -f "$work/token" "$work/op.json"

KUBECONFIG="$work/kubeconfig" verify_agent || die "le nouveau jeton ne respecte pas le périmètre : rien n'est écrit dans Doppler" 5
digest=$(_kube_access_digest "$work/kubeconfig") || die "empreinte impossible" 5

# Paire précédente conservée (fichiers 0600 du dossier temporaire, jamais
# affichés) pour la restaurer si la seconde écriture échoue : une rotation
# ratée ne doit pas casser la copie encore utilisable.
# Première émission (clé absente) : rien à préserver. Clé présente mais non
# sauvegardable, ou état Doppler illisible : rotation abandonnée.
had_prev=0
bash "$HERE/doppler-safe.sh" has "$SECRET" >/dev/null 2>&1
case $? in
  0)
    doppler secrets get "$SECRET" --project infrastructure --config prd --plain >"$work/prev" 2>/dev/null && [ -s "$work/prev" ] ||
      die "sauvegarde de la copie actuelle impossible : rotation abandonnée (rien n'a changé)" 6
    had_prev=1 ;;
  1) ;;
  *) die "état Doppler illisible : rotation abandonnée (rien n'a changé)" 6 ;;
esac
bash "$HERE/doppler-safe.sh" set "$SECRET" <"$work/kubeconfig" || die "écriture Doppler $SECRET impossible (rien n'a changé)" 6
if ! printf %s "$digest" | bash "$HERE/doppler-safe.sh" set "${SECRET}_SHA256"; then
  if [ "$had_prev" = 1 ] && bash "$HERE/doppler-safe.sh" set "$SECRET" <"$work/prev"; then
    die "écriture ${SECRET}_SHA256 impossible : paire précédente restaurée, relancer --provision" 6
  fi
  die "écriture ${SECRET}_SHA256 impossible et paire précédente non restaurable : relancer --provision avant tout usage" 6
fi
rm -f "$work/prev"
rm -f "$work/kubeconfig"
echo "AGENT_TOKEN=PROVISIONED expires=$expires sha256=${digest:0:12}…"

# --- relecture depuis Doppler par le circuit canonique
KUBECONFIG="" bash "$0" --verify
