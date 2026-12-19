#!/usr/bin/env bash
# PLT-935 : écritures, OOM et évictions des runners CI, mesurés depuis Prometheus.
#
# Pourquoi : le volume d'écritures des runners CI et leur stabilité (OOM,
# évictions) se mesurent depuis les métriques du cluster, jamais depuis une
# mesure physique de l'hôte (PLT-885). Ce script rend le rapport versionné :
# une ligne par workload CI, le total comparé aux bases de 134 et 290 Go/jour,
# les OOM et les évictions de la fenêtre.
#
# Source des valeurs : Prometheus, par le proxy de lecture de
# scripts/kubectl-ro.sh (scripts/lib/kube-read.sh). Aucune écriture, aucun
# secret, aucune mesure physique de l'hôte.
#
# Workloads mesurés (workload|scale-set|namespace) :
#   homelab-infra-ci|homelab-infra-ci-arc|arc-runners
#   website|website-ci-arc|arc-runners-website
#   agent-harness|agent-harness-ci-arc|arc-runners-agent-harness
#   kube-ops-pr|kube-ops-pr-ci-arc|arc-runners-kube-ops-pr
#   kube-ops|kube-ops-ci-arc|arc-runners-kube-ops
#
# Usage :
#   bash scripts/ci-write-measurement.sh [--days N] [--cluster homelab|oracle-a1]
#                                         [--input FICHIER] [--sortie FICHIER]
#
# Options :
#   --days N        fenêtre de mesure, en jours (1 par défaut).
#   --cluster C     cluster lu (homelab par défaut, oracle-a1 possible).
#   --input F       réponses Prometheus locales (JSON) au lieu du cluster : le
#                   fichier contient les clés writes, writes_namespace, oom et
#                   evictions (une réponse vector Prometheus par clé). Mode
#                   hors ligne, utilisé par les tests.
#   --sortie F      rapport écrit dans F (stdout par défaut).
#
# Codes de sortie : 0 (rapport rendu), 1 (usage), 2 (Prometheus inaccessible :
# aucune valeur n'est inventée), 3 (réponse Prometheus illisible).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROM_PATH='/api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/query'

# Les bases de PLT-885 reprises par PLT-935 : niveau de référence et plafond
# du volume d'écritures CI, exprimés en Go par jour (1 Go = 10^9 octets).
BASE_REFERENCE_GO=134
BASE_CEILING_GO=290
GO_BYTES=1000000000

WORKLOADS=(
  'homelab-infra-ci|homelab-infra-ci-arc|arc-runners'
  'website|website-ci-arc|arc-runners-website'
  'agent-harness|agent-harness-ci-arc|arc-runners-agent-harness'
  'kube-ops-pr|kube-ops-pr-ci-arc|arc-runners-kube-ops-pr'
  'kube-ops|kube-ops-ci-arc|arc-runners-kube-ops'
)

usage() {
  sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

die_usage() {
  echo "ci-write-measurement: usage invalide : $*" >&2
  usage >&2
  exit 1
}

days=1
cluster=homelab
input=''
output=''

while [[ $# -gt 0 ]]; do
  case "$1" in
    --days)
      [[ $# -ge 2 ]] || die_usage '--days sans valeur'
      days="$2"
      shift 2
      ;;
    --cluster)
      [[ $# -ge 2 ]] || die_usage '--cluster sans valeur'
      cluster="$2"
      shift 2
      ;;
    --input)
      [[ $# -ge 2 ]] || die_usage '--input sans valeur'
      input="$2"
      shift 2
      ;;
    --sortie | --output)
      [[ $# -ge 2 ]] || die_usage '--sortie sans valeur'
      output="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die_usage "option inconnue : $1"
      ;;
  esac
done

[[ "$days" =~ ^[0-9]+$ && "$days" -ge 1 ]] || die_usage "--days doit être un entier positif (reçu : $days)"
case "$cluster" in
  homelab | oracle-a1) ;;
  *) die_usage "--cluster inconnu : $cluster" ;;
esac
command -v jq >/dev/null || {
  echo 'ci-write-measurement: jq est requis' >&2
  exit 1
}

# --- Sélecteurs -----------------------------------------------------------
# Le nom du pod runner porte le nom du scale set ARC, qui est le releaseName
# de l'Application (`<workload>-arc` ou `<workload>-ci-arc` selon le dépôt).
# Deux formes de suffixe, donc deux label_replace enchaînés.
ns_regex=''
pod_regex=''
arc_workloads=''
ci_workloads=''
for entry in "${WORKLOADS[@]}"; do
  IFS='|' read -r workload scale_set namespace <<<"$entry"
  ns_regex+="${ns_regex:+|}${namespace}"
  pod_regex+="${pod_regex:+|}${scale_set}-.+"
  if [[ "$scale_set" == *-ci-arc ]]; then
    ci_workloads+="${ci_workloads:+|}${workload}"
  else
    arc_workloads+="${arc_workloads:+|}${workload}"
  fi
done

# label_replace <vecteur> : ajoute le label workload à partir du nom du pod.
attribute_workload() { # attribute_workload <vecteur>
  local vector="$1" out="$vector"
  if [[ -n "$arc_workloads" ]]; then
    out="label_replace(${out}, \"workload\", \"\$1\", \"pod\", \"^(${arc_workloads})-arc-.+\$\")"
  fi
  if [[ -n "$ci_workloads" ]]; then
    out="label_replace(${out}, \"workload\", \"\$1\", \"pod\", \"^(${ci_workloads})-ci-arc-.+\$\")"
  fi
  printf '%s' "$out"
}

writes_vector="increase(container_fs_writes_bytes_total{namespace=~\"${ns_regex}\",pod=~\"(${pod_regex})\",container!=\"\",container!=\"POD\"}[${days}d])"
oom_vector="max_over_time(kube_pod_container_status_last_terminated_reason{reason=\"OOMKilled\",namespace=~\"${ns_regex}\",pod=~\"(${pod_regex})\"}[${days}d])"
evictions_vector="max_over_time(kube_pod_status_reason{reason=\"Evicted\",namespace=~\"${ns_regex}\",pod=~\"(${pod_regex})\"}[${days}d])"

query_writes_workload="sum by (workload) ($(attribute_workload "$writes_vector"))"
query_writes_namespace="sum by (namespace) (increase(container_fs_writes_bytes_total{namespace=~\"${ns_regex}\",container!=\"\",container!=\"POD\"}[${days}d]))"
query_oom="count by (workload) ($(attribute_workload "$oom_vector > 0"))"
query_evictions="count by (workload) ($(attribute_workload "$evictions_vector > 0"))"

# --- Lecture --------------------------------------------------------------
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ci-write-measurement.XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

read_prom() { # read_prom <clé> <promql> -> fichier JSON de la réponse
  local key="$1" promql="$2" encoded out="$WORK/$1.json"
  if [[ -n "$input" ]]; then
    jq -e --arg key "$key" 'has($key)' "$input" >/dev/null 2>&1 || {
      echo "ci-write-measurement: la famille $key est absente de $input" >&2
      exit 2
    }
    jq --arg key "$key" '.[$key]' "$input" >"$out" || {
      echo "ci-write-measurement: la famille $key de $input est illisible" >&2
      exit 3
    }
    return 0
  fi
  # shellcheck source=scripts/lib/kube-read.sh
  source "$ROOT/scripts/lib/kube-read.sh"
  kro_session_begin "$WORK"
  encoded="$(jq -rn --arg q "$promql" '$q|@uri')"
  if ! KUBECTL_RO_CLUSTER="$cluster" kro get --raw "${PROM_PATH}?query=${encoded}" >"$out" 2>"$WORK/$1.err"; then
    echo "ci-write-measurement: Prometheus inaccessible (cluster $cluster) : $(tr -d '\n' <"$WORK/$1.err" | cut -c1-200)" >&2
    exit 2
  fi
  if ! jq -e '.status == "success"' "$out" >/dev/null 2>&1; then
    echo "ci-write-measurement: réponse Prometheus illisible pour $key" >&2
    exit 3
  fi
}

read_prom writes "$query_writes_workload"
read_prom writes_namespace "$query_writes_namespace"
read_prom oom "$query_oom"
read_prom evictions "$query_evictions"

# --- Valeurs --------------------------------------------------------------
# workload -> octets écrits sur la fenêtre, ou vide si la série est absente.
value_for() { # value_for <famille> <workload>
  jq -r --arg family "$1" --arg workload "$2" '
    [ (.data.result // [])[]
      | select(.metric.workload == $workload)
      | .value[1] ]
    | if length == 0 then "" else (.[0] | tonumber) end
  ' "$WORK/$1.json"
}

count_for() { # count_for <famille> <workload> -> entier
  local raw
  raw="$(value_for "$1" "$2")"
  if [[ -z "$raw" ]]; then
    echo 0
  else
    printf '%.0f' "$raw"
  fi
}

go_format() { # go_format <octets> -> "12,34"
  awk -v bytes="${1:-0}" 'BEGIN { printf "%.2f", bytes / 1000000000 }' | tr '.' ','
}

percent_of() { # percent_of <valeur> <base> -> "+8,7" ou "-49,8"
  awk -v v="${1:-0}" -v b="${2:-1}" 'BEGIN { printf "%+.1f", (v / b - 1) * 100 }' | tr '.' ','
}

total_bytes=0
declare -A WRITES OOM EVICTIONS
for entry in "${WORKLOADS[@]}"; do
  IFS='|' read -r workload scale_set namespace <<<"$entry"
  raw="$(value_for writes "$workload")"
  WRITES["$workload"]="$raw"
  OOM["$workload"]="$(count_for oom "$workload")"
  EVICTIONS["$workload"]="$(count_for evictions "$workload")"
  if [[ -n "$raw" ]]; then
    total_bytes="$(awk -v a="$total_bytes" -v b="$raw" 'BEGIN { printf "%.0f", a + b }')"
  fi
done

reference_bytes=$((BASE_REFERENCE_GO * GO_BYTES))
ceiling_bytes=$((BASE_CEILING_GO * GO_BYTES))

# Contrôle de l'attribution : la somme par workload doit couvrir le volume des
# namespaces dédiés. Un écart signale une attribution non établie (le nom des
# pods ne porte pas le scale set) : le rapport le dit, il ne le cache pas.
namespace_total=0
for entry in "${WORKLOADS[@]}"; do
  IFS='|' read -r workload scale_set namespace <<<"$entry"
  raw="$(jq -r --arg ns "$namespace" '
    [ (.data.result // [])[] | select(.metric.namespace == $ns) | .value[1] ]
    | if length == 0 then 0 else (.[0] | tonumber) end
  ' "$WORK/writes_namespace.json")"
  namespace_total="$(awk -v a="$namespace_total" -v b="$raw" 'BEGIN { printf "%.0f", a + b }')"
done
attribution_ok='établie'
awk -v a="$total_bytes" -v b="$namespace_total" 'BEGIN { exit !(a > 0 && b > 0 && a >= b * 0.95) }' || attribution_ok='non établie'

now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

render() {
  cat <<EOF
# Écritures CI, OOM et évictions — mesure PLT-935

- Fenêtre : $days jour(s) se terminant le $now
- Source : Prometheus (cAdvisor \`container_fs_writes_bytes_total\`, kube-state-metrics \`kube_pod_container_status_last_terminated_reason\` et \`kube_pod_status_reason\`), cluster \`$cluster\`, via le proxy de lecture \`scripts/kubectl-ro.sh\`.
- Aucune mesure physique de l'hôte : les valeurs viennent des métriques du cluster.
- 1 Go = 10^9 octets.

## Écritures, OOM et évictions par workload

| Workload | Scale set | Namespace | Écritures (Go/jour) | OOMKilled (fenêtre) | Évictions (fenêtre) |
| --- | --- | --- | --- | --- | --- |
EOF
  for entry in "${WORKLOADS[@]}"; do
    IFS='|' read -r workload scale_set namespace <<<"$entry"
    raw="${WRITES[$workload]}"
    if [[ -z "$raw" ]]; then
      cell='aucune série'
    else
      cell="$(go_format "$raw")"
    fi
    printf '| %s | `%s` | `%s` | %s | %s | %s |\n' \
      "$workload" "$scale_set" "$namespace" "$cell" "${OOM[$workload]}" "${EVICTIONS[$workload]}"
  done
  printf '\n**Total CI (5 workloads) : %s Go/jour**\n\n' "$(go_format "$total_bytes")"

  cat <<EOF
## Rappel des bases (PLT-885, reprises par PLT-935)

| Base | Valeur | Écart du total CI | Verdict |
| --- | --- | --- | --- |
| Référence | $BASE_REFERENCE_GO Go/jour | $(percent_of "$total_bytes" "$reference_bytes") % | $(awk -v a="$total_bytes" -v b="$reference_bytes" 'BEGIN { print (a > b) ? "au-dessus de la référence" : "sous la référence" }') |
| Plafond | $BASE_CEILING_GO Go/jour | $(percent_of "$total_bytes" "$ceiling_bytes") % | $(awk -v a="$total_bytes" -v b="$ceiling_bytes" 'BEGIN { print (a > b) ? "au-dessus du plafond" : "sous le plafond" }') |

## Contrôle des namespaces (référence)

| Namespace | Écritures (Go/jour) |
| --- | --- |
EOF
  for entry in "${WORKLOADS[@]}"; do
    IFS='|' read -r workload scale_set namespace <<<"$entry"
    raw="$(jq -r --arg ns "$namespace" '
      [ (.data.result // [])[] | select(.metric.namespace == $ns) | .value[1] ]
      | if length == 0 then 0 else (.[0] | tonumber) end
    ' "$WORK/writes_namespace.json")"
    printf '| `%s` | %s |\n' "$namespace" "$(go_format "$raw")"
  done
  cat <<EOF

Attribution par workload : $attribution_ok. Le namespace \`arc-runners\` héberge aussi le scale set
\`homelab-iac-pilot-arc\*, qui n'est pas l'un des cinq workloads mesurés : l'écart entre le total par
workload et le total par namespace est attendu. Un écart plus large signale une attribution non
établie (le nom du pod ne porte pas le scale set) : les valeurs par namespace font alors foi.

Un « aucune série » est l'absence de série sur la fenêtre, pas un zéro mesuré. Un zéro est un zéro
observé.

## Requêtes

\`\`\`
$query_writes_workload
$query_writes_namespace
$query_oom
$query_evictions
\`\`\`
EOF
}

report="$(render)"
if [[ -n "$output" ]]; then
  printf '%s\n' "$report" >"$output" || {
    echo "ci-write-measurement: écriture impossible dans $output" >&2
    exit 1
  }
else
  printf '%s\n' "$report"
fi
