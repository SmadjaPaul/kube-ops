#!/usr/bin/env bash
# Read-only ad hoc kubectl through the canonical operator access (AGENTS.md).
#
# Usage: bash scripts/kubectl-ro.sh [--cluster homelab|oracle-a1] <get|describe|logs|top|events|api-resources|version> [args...]
#        bash scripts/kubectl-ro.sh hubble <status|observe [filtres]>   (homelab, PRD-88)
#   bash scripts/kubectl-ro.sh get applications -n argocd
#   bash scripts/kubectl-ro.sh --cluster oracle-a1 get nodes   # OKE (PLT-257)
#   bash scripts/kubectl-ro.sh logs -n cilium ds/cilium --tail=50
#   bash scripts/kubectl-ro.sh get --raw '/api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/query?query=up'
#
# Access comes from scripts/lib/kube-preflight.sh (Doppler bootstrap, SHA-256,
# TLS, API auth): the verified kubeconfig lives in a 0600 temp dir for this
# process only and is removed on exit. It is never copied elsewhere.
# Prefer `just status-app`, `just diagnose-app`, `just runtime-inventory` for
# Argo evidence; use this wrapper for anything they do not cover.
#
# --cluster oracle-a1 (PLT-257) reads OKE through NetBird or the bastion (private API of the VCN, server taken from the Doppler kubeconfig, no fixed IP) with
# the read-only ServiceAccount argocd/agent-operator, from Doppler
# KUBERNETES_AGENT_OPERATOR_KUBECONFIG_ORACLE_A1 (+ _SHA256). Never the operator
# copy nor an OCI exec kubeconfig; the effective identity is checked before any
# command. Only valid as the first argument (after the verb it stays refused).
#
# Identity on homelab (PLT-312 M5, PLT-420). Default `agent` (KUBECTL_RO_IDENTITY unset = agent): the limited
# ServiceAccount agent-operator/agent-operator (RBAC view + cluster read, no Secret data), from
# Doppler KUBERNETES_AGENT_OPERATOR_KUBECONFIG (+ _SHA256). When that copy is missing, expired or
# not accepted by the API there is NO fallback to the operator copy: exit 2 with the reason and the
# renewal command. KUBECTL_RO_IDENTITY=operator is the explicit, visible rollback (legacy operator
# copy). The former `auto` mode (silent fallback) no longer exists. The client-side filtering below
# stays as a second layer: the API-side RBAC of the ServiceAccount is the first.
# `auth whoami` (exact form) prints the effective identity and its source; no
# other `auth` form is admitted (can-i, reconcile...).
# The ServiceAccount token is short-lived (24 h, issued by Paul): renew with
#   AGENT_TOKEN_DURATION=24h bash scripts/agent-operator-token.sh --provision      (homelab)
#   AGENT_TOKEN_DURATION=24h bash scripts/agent-operator-oke-token.sh --provision  (oracle-a1)
#
# In-cluster mode (PLT-390 lot 3): KUBECTL_RO_IN_CLUSTER=1, inside a pod, for the cluster that pod runs in only
# (KUBECTL_RO_IN_CLUSTER_CLUSTER, default homelab; oracle-a1 for the OKE post-merge runner, PLT-407: identity
# system:serviceaccount:arc-runners-oke:kube-ops-post-merge-oke, RBAC in k8s/clusters/oracle-a1/arc-runner/rbac.yaml). No Doppler and no
# kubeconfig: kubectl uses the pod's own ServiceAccount token, and the effective identity must be exactly
# system:serviceaccount:arc-runners-kube-ops:kube-ops-post-merge (post-merge runner, RBAC in
# k8s/optional/github-actions-arc-kube-ops/rbac.yaml). All the filters above still apply.
#
# Refused: any verb outside the list above; Secret contents (get secret with
# -o/--output other than `-o name`, -v>=6); flags that swap credentials or weaken TLS;
# --raw except the exact form `get --raw <path>` where <path> is a read-only
# Prometheus/Loki query API reached through the API server service proxy
# (monitoring/kube-prometheus-stack-prometheus:9090, monitoring/loki-gateway:80,
# monitoring/loki:3100). The API-side RBAC decides whether the identity may do it.
# Query strings must be percent-encoded (PromQL/LogQL).
#
# PLT-693 : the pods and statefulsets of the namespace optio carry the key
# OPTIO_CREDENTIAL_SECRET as a literal value (Optio 0.26.4): reading it gives the
# secret that opens Optio's internal credential endpoint, hence a GitHub token in
# write for the repo. So, in that namespace (or with --all-namespaces), the workload
# reads that can return a value are refused, and `-o json` is returned without any
# environment value (filter scripts/lib/optio-env-strip.jq : names and valueFrom
# references stay readable). The table and `-o name` carry no value.
#
# Hubble flows (PRD-88, homelab only): `hubble status` or `hubble observe` with the
# filters of HUBBLE_VALUE_FLAGS / HUBBLE_BOOL_FLAGS only (--last <= 1000, no
# --follow, --all, --server, TLS, --port-forward or config flag). The wrapper opens
# `kubectl port-forward svc/hubble-relay` on 127.0.0.1 (random port) with the same
# identity, runs the local `hubble` CLI against it with an empty environment
# (no HUBBLE_* override, no config file), then closes the tunnel. API side:
# Role kube-system/agent-operator-hubble-relay (create pods/portforward) and the
# matchCondition not-hubble-relay-portforward of agent-operator-guard (pod
# hubble-relay-<hash>-<suffix> only). KUBECTL_RO_HUBBLE_PLAN=1 prints the hubble
# command after the filters and exits before any cluster access (tests).
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

refuse() { echo "kubectl-ro: refusé : $*" >&2; exit 64; }

# --- cluster selector (first argument only; PLT-257)
cluster=homelab
if [ "${1:-}" = --cluster ]; then
  [ "$#" -ge 2 ] || refuse "--cluster sans valeur (homelab|oracle-a1)"
  case "$2" in
    homelab|oracle-a1) cluster=$2 ;;
    *) refuse "cluster '$2' inconnu (homelab|oracle-a1)" ;;
  esac
  shift 2
fi

# --- identity selector (homelab only; oracle-a1 is always the read-only ServiceAccount)
identity_mode=${KUBECTL_RO_IDENTITY:-agent}
case "$identity_mode" in
  agent|operator) ;;
  auto) refuse "KUBECTL_RO_IDENTITY=auto n'existe plus (PLT-420 : plus de repli silencieux vers l'opérateur) ; défaut agent, operator = retour arrière explicite" ;;
  *) refuse "KUBECTL_RO_IDENTITY='$identity_mode' inconnu (agent|operator)" ;;
esac

[ "$#" -ge 1 ] || refuse "verbe manquant (get|describe|logs|top|events|api-resources|version|auth whoami)"

verb=$1
case "$verb" in
  -*) refuse "'$verb' placé avant le verbe : le verbe vient en premier (ex. 'get pods -n ns', pas '-n ns get pods'). Seul '--cluster <nom>' peut précéder le verbe." ;;
esac
whoami_mode=0
if [ "$verb" = auth ]; then
  [ "$#" = 2 ] && [ "$2" = whoami ] || refuse "auth : seule la forme exacte 'auth whoami' est admise"
  whoami_mode=1
fi
# --- Hubble flows (PRD-88): positive allowlist, checked before any access
HUBBLE_VALUE_FLAGS=' namespace from-namespace to-namespace pod from-pod to-pod workload from-workload to-workload'
HUBBLE_VALUE_FLAGS+=' ip from-ip to-ip port from-port to-port label from-label to-label service from-service to-service'
HUBBLE_VALUE_FLAGS+=' fqdn from-fqdn to-fqdn identity from-identity to-identity node-name protocol type verdict'
HUBBLE_VALUE_FLAGS+=' traffic-direction since until last output '
HUBBLE_BOOL_FLAGS=' not print-node-name print-policy-names '
HUBBLE_LAST_MAX=1000
hubble_mode=0
hubble_args=()
hubble_value_check() { # hubble_value_check FLAG VALUE
  local f=$1 v=$2
  case "$v" in -*|'') refuse "hubble : valeur manquante ou option à la place de la valeur pour --$f" ;; esac
  case "$f" in
    last) [[ "$v" =~ ^[0-9]{1,4}$ ]] && [ "$((10#$v))" -ge 1 ] && [ "$((10#$v))" -le "$HUBBLE_LAST_MAX" ] ||
      refuse "hubble : --last entier de 1 à $HUBBLE_LAST_MAX" ;;
    verdict) case "$v" in FORWARDED|DROPPED|ERROR|AUDIT|REDIRECTED|TRACED|TRANSLATED) ;; *) refuse "hubble : --verdict '$v' inconnu" ;; esac ;;
    output) case "$v" in compact|dict|json|jsonpb|table) ;; *) refuse "hubble : --output '$v' (compact|dict|json|jsonpb|table)" ;; esac ;;
    *) [[ "$v" =~ ^[A-Za-z0-9*][A-Za-z0-9._:/=,@+*-]{0,252}$ ]] || refuse "hubble : valeur '$v' de --$f invalide" ;;
  esac
}
if [ "$verb" = hubble ]; then
  hubble_mode=1
  [ "$cluster" = homelab ] || refuse "hubble : homelab seulement (pas de droit de port-forward agent sur oracle-a1)"
  [ "${KUBECTL_RO_IN_CLUSTER:-}" != 1 ] || refuse "hubble : pas de port-forward en mode in-cluster"
  [ "$#" -ge 2 ] || refuse "hubble : 'hubble status' ou 'hubble observe [filtres]'"
  case "$2" in
    status) [ "$#" = 2 ] || refuse "hubble status ne prend pas d'option" ;;
    observe) ;;
    *) refuse "hubble : sous-commande '$2' hors liste (status|observe)" ;;
  esac
  hubble_args=("$2")
  set -- "${@:3}"
  while [ "$#" -gt 0 ]; do
    a=$1
    shift
    case "$a" in
      -n) a=--namespace ;; -l) a=--label ;; -t) a=--type ;; -o) a=--output ;;
      -n=*|-l=*|-t=*|-o=*) refuse "hubble : forme '$a' non admise (--option valeur ou --option=valeur)" ;;
      --*) ;;
      *) refuse "hubble : argument '$a' hors liste (filtres --option valeur seulement)" ;;
    esac
    flag=${a#--}
    val=""
    has_val=0
    case "$flag" in *=*) val=${flag#*=}; flag=${flag%%=*}; has_val=1 ;; esac
    if [[ "$HUBBLE_BOOL_FLAGS" == *" $flag "* ]]; then
      [ "$has_val" = 0 ] || refuse "hubble : --$flag ne prend pas de valeur"
      hubble_args+=("--$flag")
    elif [[ "$HUBBLE_VALUE_FLAGS" == *" $flag "* ]]; then
      if [ "$has_val" = 0 ]; then
        [ "$#" -ge 1 ] || refuse "hubble : --$flag sans valeur"
        val=$1
        shift
      fi
      hubble_value_check "$flag" "$val"
      hubble_args+=("--$flag" "$val")
    else
      refuse "hubble : option '--$flag' hors liste blanche (ni follow, all, server, TLS, port-forward, config)"
    fi
  done
  if [ "${KUBECTL_RO_HUBBLE_PLAN:-0}" = 1 ]; then
    printf 'KUBECTL_RO_HUBBLE_PLAN=hubble --server 127.0.0.1:<port>'
    printf ' %q' "${hubble_args[@]}"
    printf '\n'
    exit 0
  fi
  command -v hubble >/dev/null 2>&1 || { echo "kubectl-ro: hubble : CLI 'hubble' absente (brew install hubble)" >&2; exit 2; }
fi

case "$verb" in
  get|describe|logs|top|events|api-resources|version|auth|hubble) ;;
  *) refuse "verbe '$verb' hors liste blanche (lecture seule : get|describe|logs|top|events|api-resources|version)" ;;
esac

# --- metrics: `get --raw <path>` limited to the monitoring query APIs (PLT-167/187)
RAW_MAX=4096
RAW_SVC='/api/v1/namespaces/monitoring/services'
RAW_LABEL='label/[A-Za-z_][A-Za-z0-9_]*/values'
RAW_PROM="kube-prometheus-stack-prometheus:9090/proxy/api/v1/(query|query_range|series|labels|$RAW_LABEL)"
RAW_LOKI="(loki-gateway:80|loki:3100)/proxy/loki/api/v1/(query|query_range|series|labels|$RAW_LABEL)"
RAW_PATH_RE="^$RAW_SVC/($RAW_PROM|$RAW_LOKI)\$"
# query: unreserved chars, & = + , : and printable %XX (literal '/', '?', '#' refused; %2F/%3F
# only reach the backend as decoded query values, never the proxied path)
RAW_QUERY_RE='^([A-Za-z0-9._~=&+,:-]|%[2-7][0-9A-Fa-f])*$'
raw_check() { # raw_check PATH -> refuse unless allowed
  local raw=$1 path query="" LC_ALL=C
  [ "${#raw}" -le "$RAW_MAX" ] || refuse "--raw : chemin trop long (> $RAW_MAX)"
  case "$raw" in *..*|*//*|*'#'*|*\\*) refuse "--raw : '..', '//', '#' ou '\\' interdits" ;; esac
  path=${raw%%\?*}
  [ "$path" = "$raw" ] || query=${raw#*\?}
  [[ "$path" =~ $RAW_PATH_RE ]] ||
    refuse "--raw '$path' : seul le proxy de lecture Prometheus/Loki est autorisé ($RAW_SVC/{kube-prometheus-stack-prometheus:9090|loki-gateway:80|loki:3100}/proxy/.../(query|query_range|series|labels|label/<nom>/values))"
  [[ "$query" =~ $RAW_QUERY_RE ]] ||
    refuse "--raw : paramètres de requête invalides (encoder PromQL/LogQL en %XX ; un seul '?', pas de '/' ni de caractère de contrôle)"
}
raw_mode=0
filter_args=()
[ "$hubble_mode" = 1 ] || filter_args=("${@:2}")
for arg in ${filter_args[@]+"${filter_args[@]}"}; do
  case "$(printf '%s' "$arg" | tr '[:upper:]' '[:lower:]')" in --raw|--raw=*) raw_mode=1 ;; esac
done
if [ "$raw_mode" = 1 ]; then
  if [ "$verb" = get ] && [ "$#" = 3 ] && [ "$2" = --raw ]; then
    raw_check "$3"
  elif [ "$verb" = get ] && [ "$#" = 2 ] && [ "${2#--raw=}" != "$2" ]; then
    raw_check "${2#--raw=}"
  else
    refuse "--raw : seule la forme exacte 'get --raw <chemin>' est autorisée (aucune autre option)"
  fi
fi

secret_ref=0
output_flag=0
next_is_output=0
for arg in ${filter_args[@]+"${filter_args[@]}"}; do
  lower=$(printf '%s' "$arg" | tr '[:upper:]' '[:lower:]')
  if [ "$next_is_output" = 1 ]; then
    next_is_output=0
    [ "$lower" = name ] || output_flag=1
    continue
  fi
  case "$arg" in
    # kubectl (pflag) reads --a_b as --a-b: normalize before matching
    --*) lower=${lower//_/-} ;;
    # grouped short flags (-Aoyaml = -A -o yaml, -Av8, -Rf dir) would dodge the checks below:
    # only value-taking shorthands may carry a suffix (-oname, -nmonitoring, -lapp=x, -cname, -Lcol)
    -[!-]?*)
      case "$arg" in
        -[onlcL]*) ;;
        *) refuse "option '$arg' : options courtes groupées ou collées interdites (les séparer : -A -o ...)" ;;
      esac ;;
  esac
  case "$lower" in
    --kubeconfig|--kubeconfig=*|--token|--token=*|--as|--as=*|--as-group|--as-group=*|--as-uid|--as-uid=*|\
    --server|--server=*|-s|-s*|--user|--user=*|--context|--context=*|--cluster|--cluster=*|\
    --client-key|--client-key=*|--client-certificate|--client-certificate=*|--username|--username=*|--password|--password=*)
      refuse "option '$arg' : l'accès vient uniquement de kube-preflight.sh" ;;
    --kuberc|--kuberc=*|--profile|--profile=*|--profile-output|--profile-output=*|--cache-dir|--cache-dir=*|\
    --as-user-extra|--as-user-extra=*|--log-file|--log-file=*|--log-dir|--log-dir=*|--log-backtrace-at|--log-backtrace-at=*)
      refuse "option '$arg' : préférences/impersonation/écriture de fichiers non autorisées" ;;
    --insecure-skip-tls-verify|--insecure-skip-tls-verify=*|--insecure-skip-tls-verify-backend|--insecure-skip-tls-verify-backend=*|--certificate-authority|--certificate-authority=*|--tls-server-name|--tls-server-name=*)
      refuse "option '$arg' : TLS non contournable" ;;
    --raw|--raw=*)
      [ "$raw_mode" = 1 ] || refuse "option '$arg' : accès API brut non autorisé" ;;
    -v|-v=*|-v[0-9]*|--v|--v=*|--vmodule|--vmodule=*)
      refuse "option '$arg' : la verbosité kubectl affiche les corps HTTP (Secrets compris)" ;;
    -k|-k*|--kustomize|--kustomize=*|--filename|--filename=*|-r|-R|--recursive|--recursive=*|-f?*)
      refuse "option '$arg' : lecture par fichier/kustomize non autorisée (nommer la ressource)" ;;
    -w|--watch|--watch=*|--watch-only|--watch-only=*|--follow|--follow=*)
      refuse "option '$arg' : sortie non bornée (pas de watch/follow)" ;;
    -f)
      [ "$verb" != logs ] || refuse "option '-f' : sortie non bornée (utiliser --tail=N)"
      refuse "option '-f' : lecture par fichier non autorisée (nommer la ressource)" ;;
    -oname|--output=name) ;;
    -o|--output)
      next_is_output=1 ;;
    -o*|--output=*|--template|--template=*|--sort-by|--sort-by=*)
      output_flag=1 ;;
  esac
  # secret / secrets / sec, alone, in a comma list, or as type/name
  if printf '%s' "$lower" | grep -Eq '(^|[,/])(secret|secrets|sec)($|[,/.])'; then
    secret_ref=1
  fi
done

# a dangling -o/--output (no value) counts as an output flag
[ "$next_is_output" = 0 ] || output_flag=1
if [ "$verb" = get ] && [ "$secret_ref" = 1 ] && [ "$output_flag" = 1 ]; then
  refuse "contenu d'un Secret (get secret avec -o/--output) ; utiliser 'get secret' sans -o ou 'describe secret' (tailles seulement)"
fi

# --- PLT-693 : le namespace optio porte la clé OPTIO_CREDENTIAL_SECRET en valeur
# littérale dans la spécification de ses pods (Optio 0.26.4, POD_ENV_KEYS) : la lire
# donne le secret qui ouvre le point d'entrée interne d'Optio, donc un jeton GitHub
# en écriture sur le dépôt. Ce chemin est le chemin de lecture des agents : aucune
# valeur d'environnement du namespace optio n'en sort (noms et références valueFrom
# lisibles, JSON nettoyé par le filtre jq). Le droit RBAC cluster-wide du rôle `view`
# reste le premier niveau (résiduel dans docs/operations/optio-credential-secret.md).
OPTIO_SECRET_NAMESPACE=optio
OPTIO_ENV_STRIP_FILTER="$HERE/lib/optio-env-strip.jq"
optio_res=""; optio_ns=""; optio_out=""; optio_all=0; optio_next=""
for arg in ${filter_args[@]+"${filter_args[@]}"}; do
  case "$optio_next" in
    ns) optio_ns=$arg; optio_next=""; continue ;;
    out) optio_out=$arg; optio_next=""; continue ;;
  esac
  case "$arg" in
    -n|--namespace) optio_next=ns ;;
    -n=*|--namespace=*) optio_ns=${arg#*=} ;;
    -n?*) optio_ns=${arg#-n} ;;
    -A|--all-namespaces) optio_all=1 ;;
    -o|--output) optio_next=out ;;
    -o=*|--output=*) optio_out=${arg#*=} ;;
    -o?*) optio_out=${arg#-o} ;;
    -*) ;;
    *) [ -n "$optio_res" ] || optio_res=$arg ;;
  esac
done
optio_scope=0
[ "$optio_ns" = "$OPTIO_SECRET_NAMESPACE" ] && optio_scope=1
[ "$optio_all" = 1 ] && optio_scope=1
optio_spec=0
for candidate in ${optio_res//,/ }; do
  case "${candidate%%/*}" in
    pod|pods|po|statefulset|statefulsets|sts) optio_spec=1 ;;
  esac
done
optio_sanitize=0
if [ "$optio_scope" = 1 ] && [ "$optio_spec" = 1 ]; then
  optio_out=$(printf '%s' "$optio_out" | tr '[:upper:]' '[:lower:]')
  case "$verb" in
    get)
      case "$optio_out" in
        ""|name|wide) : ;;
        json) optio_sanitize=1 ;;
        *) refuse "lecture des workloads du namespace $OPTIO_SECRET_NAMESPACE : sortie '$optio_out' refusée (leur spécification porte une clé en clair) ; utilisez -o json (valeurs d'environnement retirées), -o name ou le tableau" ;;
      esac
      ;;
    describe)
      refuse "describe des workloads du namespace $OPTIO_SECRET_NAMESPACE : refusé (leur spécification porte une clé en clair) ; utilisez 'get ... -o json' (valeurs d'environnement retirées)"
      ;;
  esac
fi
# Mode plan : la commande acceptée est affichée, sans accès cluster (tests).
if [ "${KUBECTL_RO_PLAN:-0}" = 1 ]; then
  printf 'KUBECTL_RO_PLAN=kubectl --request-timeout=30s'
  printf ' %q' "$@"
  [ "$optio_sanitize" = 1 ] && printf ' | jq -f %q' "$OPTIO_ENV_STRIP_FILTER"
  printf '\n'
  exit 0
fi

# kuberc preferences (~/.kube/kuberc) could add -o yaml or aliases behind the guard
export KUBERC=off
# shellcheck source=/dev/null
source "$HERE/lib/kube-preflight.sh"
set +e
umask 077
status_file=$(mktemp "${TMPDIR:-/tmp}/kubectl-ro.XXXXXX")
trap 'kube_access_cleanup; rm -f "$status_file"' EXIT

HOMELAB_AGENT_SECRET=KUBERNETES_AGENT_OPERATOR_KUBECONFIG
HOMELAB_AGENT_USER=system:serviceaccount:agent-operator:agent-operator
OKE_AGENT_USER=system:serviceaccount:argocd:agent-operator

effective_user() { kubectl --request-timeout=15s auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null; }

# acquire SECRET|"" : verified kubeconfig for that Doppler copy ("" = operator copy).
# Never inherit an ambient/pre-validated kubeconfig: always the canonical copy.
# In this shell, not $(...): the verified KUBECONFIG must stay exported.
acquire() {
  kube_access_cleanup
  unset KUBECONFIG KUBE_ACCESS_CANONICALIZED KUBE_ACCESS_BOOTSTRAP KUBE_ACCESS_SOURCE KUBE_ACCESS_TMPDIR KUBE_ACCESS_KUBECONFIG_SECRET
  [ -z "$1" ] || export KUBE_ACCESS_KUBECONFIG_SECRET=$1
  require_kube_access >"$status_file" 2>&1
  local rc=$?
  # the preflight may have replaced the EXIT trap; keep both cleanups
  trap 'kube_access_cleanup; rm -f "$status_file"' EXIT
  return "$rc"
}

blocked_exit() { grep -E '^(KUBE_ACCESS|REASON|NEXT_ACTION)=' "$status_file" >&2; exit 2; }

# --- read session (KUBECTL_RO_SESSION_DIR, set by kro_session_begin in lib/kube-read.sh)
# A script that reads many times pays the preflight (Doppler, SHA-256, TLS, API,
# identity: ~1.5 s) once. The verified kubeconfig is copied 0600 into the caller's
# private 0700 dir (removed by the caller's EXIT trap) and reused only while:
# same cluster and identity mode, TTL not elapsed (KUBECTL_RO_SESSION_TTL, default
# 300 s, max 900), same SHA-256 as when stored, no TLS bypass in it. Anything else:
# full preflight. The filters above run before, whatever the session.
session_dir=${KUBECTL_RO_SESSION_DIR:-}
session_ttl=${KUBECTL_RO_SESSION_TTL:-300}
case "$session_ttl" in ''|*[!0-9]*) session_ttl=300 ;; esac
[ "$session_ttl" -le 900 ] || session_ttl=900
session_name="$cluster-$identity_mode"
# stat portable : GNU (Linux) -c, BSD (macOS) -f. La forme est choisie
# explicitement, jamais enchainee : sur GNU, `stat -f` decrit le systeme de
# fichiers, l'ecrit sur stdout puis echoue, donc `stat -f ... || stat -c ...`
# lit une valeur fausse (bloc du systeme de fichiers + valeur reelle).
# Affiche "<uid> <mode en octal>" (mode sans les bits de type).
if stat -c '%a' /dev/null >/dev/null 2>&1; then
  stat_owner_mode() { stat -c '%u %a' "$1" 2>/dev/null; }
else
  stat_owner_mode() { stat -f '%u %Lp' "$1" 2>/dev/null; }
fi
if [ -n "$session_dir" ]; then
  if [ -L "$session_dir" ] || [ ! -d "$session_dir" ] || [ "$(stat_owner_mode "$session_dir")" != "$(id -u) 700" ]; then
    echo "kubectl-ro: KUBECTL_RO_SESSION_DIR ignoré (dossier absent, lien symbolique ou droits différents de 0700 à l'utilisateur courant)" >&2
    session_dir=""
  fi
fi
session_load() { # -> 0 and KUBECONFIG/KUBE_ACCESS_SOURCE/session_user set when the entry is valid
  [ -n "$session_dir" ] && [ "$session_ttl" -gt 0 ] || return 1
  local kc="$session_dir/$session_name.kubeconfig" meta="$session_dir/$session_name.meta" expires sha
  [ -f "$kc" ] && [ ! -L "$kc" ] && [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  [ "$(stat_owner_mode "$kc")" = "$(id -u) 600" ] || return 1
  expires=$(sed -n 's/^expires=//p' "$meta"); sha=$(sed -n 's/^sha256=//p' "$meta")
  case "$expires" in ''|*[!0-9]*) return 1 ;; esac
  [ "$(date +%s)" -lt "$expires" ] || return 1
  [ -n "$sha" ] && [ "$(_kube_access_sha256_stream <"$kc")" = "$sha" ] || return 1
  ! grep -qiE 'insecure-skip-tls-verify' "$kc" || return 1
  session_user=$(sed -n 's/^user=//p' "$meta")
  [ -n "$session_user" ] || return 1
  kube_access_cleanup
  KUBE_ACCESS_SOURCE="$(sed -n 's/^source=//p' "$meta")+session"
  export KUBECONFIG="$kc" KUBE_ACCESS_SOURCE
}
session_store() { # session_store USER : copy the freshly verified kubeconfig (atomic)
  [ -n "$session_dir" ] && [ "$session_ttl" -gt 0 ] && [ -n "$1" ] && [ -f "${KUBECONFIG:-}" ] || return 0
  local tmpk tmpm
  tmpk=$(mktemp "$session_dir/.kc.XXXXXX") && tmpm=$(mktemp "$session_dir/.meta.XXXXXX") || return 0
  cat "$KUBECONFIG" >"$tmpk" && chmod 600 "$tmpk" "$tmpm"
  printf 'expires=%s\nsha256=%s\nuser=%s\nsource=%s\n' "$(( $(date +%s) + session_ttl ))" \
    "$(_kube_access_sha256_stream <"$tmpk")" "$1" "${KUBE_ACCESS_SOURCE:-?}" >"$tmpm"
  mv -f "$tmpk" "$session_dir/$session_name.kubeconfig" && mv -f "$tmpm" "$session_dir/$session_name.meta" || return 0
  # same copy for this call and the next ones; the preflight temp dir goes now
  kube_access_cleanup
  export KUBECONFIG="$session_dir/$session_name.kubeconfig"
}

pod_cluster=${KUBECTL_RO_IN_CLUSTER_CLUSTER:-homelab}
case "$pod_cluster" in
  oracle-a1) IN_CLUSTER_USER=${KUBECTL_RO_IN_CLUSTER_USER:-system:serviceaccount:arc-runners-oke:kube-ops-post-merge-oke} ;;
  *) IN_CLUSTER_USER=${KUBECTL_RO_IN_CLUSTER_USER:-system:serviceaccount:arc-runners-kube-ops:kube-ops-post-merge} ;;
esac
SA_DIR=${KUBECTL_RO_SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount}
in_cluster=0
if [ "${KUBECTL_RO_IN_CLUSTER:-}" = 1 ]; then
  case "$pod_cluster" in homelab|oracle-a1) ;; *) refuse "KUBECTL_RO_IN_CLUSTER_CLUSTER '$pod_cluster' inconnu (homelab|oracle-a1)" ;; esac
  [ "$cluster" = "$pod_cluster" ] || refuse "KUBECTL_RO_IN_CLUSTER=1 : ce pod ne lit que $pod_cluster (demande : $cluster)"
  [ -r "$SA_DIR/token" ] || refuse "KUBECTL_RO_IN_CLUSTER=1 hors pod (jeton ServiceAccount absent) : pas de repli sur Doppler"
  in_cluster=1
fi

session_user=""
if [ "$in_cluster" = 1 ]; then
  unset KUBECONFIG
  # shellcheck source=lib/in-cluster-kubeconfig.sh
  . "$(dirname "${BASH_SOURCE[0]}")/lib/in-cluster-kubeconfig.sh"
  in_cluster_kcfg=$(in_cluster_kubeconfig "$SA_DIR") || refuse "KUBECTL_RO_IN_CLUSTER=1 : ca.crt ou jeton ServiceAccount illisible"
  export KUBECONFIG=$in_cluster_kcfg
  trap 'kube_access_cleanup; rm -f "$status_file" "$in_cluster_kcfg"' EXIT
  whoami_err=$(mktemp "${TMPDIR:-/tmp}/kubectl-ro-whoami.XXXXXX")
  who=$(kubectl --request-timeout=15s auth whoami -o jsonpath='{.status.userInfo.username}' 2>"$whoami_err") || who=""
  if [ -z "$who" ]; then
    # Fallback: the `sub` claim of the kubelet-mounted ServiceAccount token (identity only, never printed whole).
    # The API server still authenticates every call with this token, so RBAC remains the real boundary.
    who=$(cut -d. -f2 "$SA_DIR/token" | tr '_-' '/+' | awk '{ n = length($0) % 4; if (n) $0 = $0 substr("===", 1, 4 - n); print }' |
      base64 -d 2>/dev/null | jq -r '.sub // empty' 2>/dev/null) || who=""
    [ -z "$who" ] || echo "kubectl-ro: auth whoami indisponible ($(tr '\n' ' ' <"$whoami_err" | cut -c1-160)), identité lue du jeton ServiceAccount" >&2
  fi
  [ "$who" = "$IN_CLUSTER_USER" ] ||
    refuse "identité effective '$who' : seule $IN_CLUSTER_USER est admise en mode in-cluster (whoami: $(tr '\n' ' ' <"$whoami_err" | cut -c1-160))"
  rm -f "$whoami_err"
  session_user=$who
  export KUBE_ACCESS_SOURCE=in_cluster_serviceaccount
elif session_load; then
  :
elif [ "$cluster" = oracle-a1 ]; then
  acquire KUBERNETES_AGENT_OPERATOR_KUBECONFIG_ORACLE_A1 || blocked_exit
  who=$(effective_user)
  [ "$who" = "$OKE_AGENT_USER" ] ||
    refuse "identité effective '$who' : seule $OKE_AGENT_USER est admise sur oracle-a1"
elif [ "$identity_mode" = operator ]; then
  acquire "" || blocked_exit
else
  agent_ok=0
  if acquire "$HOMELAB_AGENT_SECRET"; then
    who=$(effective_user)
    if [ "$who" = "$HOMELAB_AGENT_USER" ]; then
      agent_ok=1
    else
      echo "REASON=agent_identity_mismatch (identité effective '$who')" >"$status_file"
    fi
  fi
  if [ "$agent_ok" = 0 ]; then
    grep -E '^(KUBE_ACCESS|REASON|NEXT_ACTION)=' "$status_file" >&2
    echo "kubectl-ro: identité agent-operator indisponible : pas de repli opérateur (Paul : AGENT_TOKEN_DURATION=24h bash scripts/agent-operator-token.sh --provision ; renouvellement automatique : docs/operations/agent-operator-token-renewal.md)" >&2
    exit 2
  fi
fi
if [ -z "$session_user" ] && [ -n "$session_dir" ]; then
  [ "$cluster" = homelab ] && [ "${agent_ok:-0}" = 1 ] || who=$(effective_user)
  session_store "$who"
fi

if [ "$whoami_mode" = 1 ]; then
  who=${session_user:-$(effective_user)}
  [ -n "$who" ] || { echo "kubectl-ro: identité illisible" >&2; exit 2; }
  echo "cluster=$cluster identity=$who source=${KUBE_ACCESS_SOURCE:-?}"
  exit 0
fi

if [ "$hubble_mode" = 1 ]; then
  # Tunnel local vers le Service hubble-relay (port 80 -> 4245 gRPC), port libre choisi
  # par kubectl, 127.0.0.1 seulement ; fermé à la sortie.
  pf_log=$(mktemp "${TMPDIR:-/tmp}/kubectl-ro-hubble.XXXXXX")
  hubble_home=$(mktemp -d "${TMPDIR:-/tmp}/kubectl-ro-hubble-home.XXXXXX")
  kubectl port-forward -n kube-system svc/hubble-relay --address 127.0.0.1 :80 >"$pf_log" 2>&1 &
  pf_pid=$!
  trap 'kill "$pf_pid" 2>/dev/null; kube_access_cleanup; rm -rf "$status_file" "$pf_log" "$hubble_home"' EXIT
  port=""
  for _ in $(seq 1 75); do
    port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9][0-9]*\) -> .*/\1/p' "$pf_log" | head -1)
    [ -z "$port" ] || break
    kill -0 "$pf_pid" 2>/dev/null || break
    sleep 0.2
  done
  if [ -z "$port" ]; then
    echo "kubectl-ro: hubble : port-forward vers kube-system/hubble-relay impossible : $(tr '\n' ' ' <"$pf_log" | cut -c1-300)" >&2
    exit 2
  fi
  env -i PATH="$PATH" HOME="$hubble_home" hubble --server "127.0.0.1:$port" "${hubble_args[@]}"
  exit $?
fi

if [ "$optio_sanitize" = 1 ]; then
  command -v jq >/dev/null 2>&1 ||
    refuse "jq absent : la sortie du namespace $OPTIO_SECRET_NAMESPACE ne peut pas être nettoyée (fermeture au refus, pas de fuite)"
  kubectl --request-timeout=30s "$@" | jq -f "$OPTIO_ENV_STRIP_FILTER"
  optio_status=("${PIPESTATUS[@]}")
  [ "${optio_status[1]:-1}" = 0 ] || {
    echo "kubectl-ro: nettoyage de la sortie impossible (jq a échoué) : rien n'est retourné" >&2
    exit 2
  }
  exit "${optio_status[0]:-1}"
fi

kubectl --request-timeout=30s "$@"
