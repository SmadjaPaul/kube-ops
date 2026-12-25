#!/usr/bin/env bash
# PLT-935 : écritures, OOM et évictions des runners CI, mesurés depuis Prometheus.
#
# Pourquoi : le volume d'écritures des runners CI et leur stabilité (OOM,
# évictions) se mesurent depuis les métriques du cluster, jamais depuis une
# mesure physique de l'hôte (PLT-885). Ce script rend le rapport versionné :
# une ligne par workload CI, le total comparé aux bases de 134 et 290 Go/jour,
# les OOM et les évictions de la fenêtre. Les bases viennent des volumes
# Longhorn : seule cette mesure leur est comparée. La couche conteneur (cAdvisor)
# est une colonne à part, jamais additionnée (double compte non exclu).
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
#   --days N        fenêtre de mesure, en jours (1 par défaut) ; les Go/jour
#                   sont le volume de la fenêtre divisé par N. Au-delà de la
#                   rétention de Prometheus (10 jours), le volume est sous-estimé.
#   --cluster C     cluster lu (homelab par défaut, oracle-a1 possible).
#   --input F       réponses Prometheus locales (JSON) au lieu du cluster : le
#                   fichier contient les clés writes (Longhorn), writes_namespace
#                   (Longhorn), writes_container (cAdvisor), oom et
#                   evictions (une réponse vector Prometheus par clé). Mode
#                   hors ligne, utilisé par les tests ; le rapport annonce alors
#                   le fichier comme source, jamais le cluster.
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

# Scale sets sans volume Longhorn : dossiers de travail en RAM (kube-ops#2708).
# Leur absence de série est attendue, elle ne rend pas le total partiel. Le
# contrat ci-writes-dashboard-test.sh vérifie cette liste contre Git.
NO_VOLUME_WORKLOADS=(website homelab-infra-ci)

usage() {
  sed -n '2,/^set -uo/{/^#/p}' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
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
# Deux formes de suffixe, donc deux label_replace enchaînés. La forme se
# déduit du scale set par rapport au workload : `homelab-infra-ci-arc` se
# termine aussi par `-ci-arc` comme chaîne, c'est sa forme relative au
# workload qui compte.
ns_regex=''
pod_regex=''
arc_workloads=''
ci_workloads=''
for entry in "${WORKLOADS[@]}"; do
  IFS='|' read -r workload scale_set namespace <<<"$entry"
  ns_regex+="${ns_regex:+|}${namespace}"
  pod_regex+="${pod_regex:+|}${scale_set}"
  if [[ "$scale_set" == "${workload}-ci-arc" ]]; then
    ci_workloads+="${ci_workloads:+|}${workload}"
  elif [[ "$scale_set" == "${workload}-arc" ]]; then
    arc_workloads+="${arc_workloads:+|}${workload}"
  else
    echo "ci-write-measurement: forme de scale set inconnue pour $workload ($scale_set)" >&2
    exit 1
  fi
done

# label_replace <vecteur> : ajoute le label workload à partir du nom du pod.
# Les deux `local` sont séparés : sur une seule ligne, bash expanse `$vector`
# avant d'avoir affecté la variable, et `set -u` transforme l'attribution par
# workload en requête vide.
attribute_workload() { # attribute_workload <vecteur>
  local vector="$1"
  local out="$vector"
  if [[ -n "$arc_workloads" ]]; then
    out="label_replace(${out}, \"workload\", \"\$1\", \"pod\", \"^(${arc_workloads})-arc-.+\$\")"
  fi
  if [[ -n "$ci_workloads" ]]; then
    out="label_replace(${out}, \"workload\", \"\$1\", \"pod\", \"^(${ci_workloads})-ci-arc-.+\$\")"
  fi
  printf '%s' "$out"
}

# Octets sur les volumes Longhorn. La source est une jauge (octets/s) relevée à
# pas fixe : somme des échantillons x 30 s, le pas de collecte de Longhorn. La sous-requête lit la jauge brute,
# pas la règle kubeops:ci_longhorn_write_bytes:rate : le rapport reste exact
# pendant les 24 h qui suivent la création de la règle. À n'exécuter que sur le
# Prometheus du cluster : Grafana Cloud ne marque pas la fin des séries fédérées
# et une sous-requête y compte plusieurs fois le même échantillon.
longhorn_volume() { # longhorn_volume <agrégat instantané>
  printf 'sum_over_time((%s)[%sd:30s]) * 30' "$1" "$days"
}
# Le nom du PVC éphémère est `<pod runner>-<volume>` : mêmes suffixes que le pod.
longhorn_vector="label_replace(max by (volume, pvc_namespace, pvc) (longhorn_volume_write_throughput{pvc_namespace=~\"${ns_regex}\",pvc=~\"(${pod_regex})-runner-.+\"}), \"pod\", \"\$1\", \"pvc\", \"(.+)\")"
writes_vector="increase(container_fs_writes_bytes_total{namespace=~\"${ns_regex}\",pod=~\"(${pod_regex})-.+\",container!=\"\",container!=\"POD\"}[${days}d])"
oom_vector="max_over_time(kube_pod_container_status_terminated_reason{reason=\"OOMKilled\",namespace=~\"${ns_regex}\",pod=~\"(${pod_regex})-.+\"}[${days}d])"
evictions_vector="max_over_time(kube_pod_status_reason{reason=\"Evicted\",namespace=~\"${ns_regex}\",pod=~\"(${pod_regex})-.+\"}[${days}d])"

query_writes_workload="$(longhorn_volume "sum by (workload) ($(attribute_workload "$longhorn_vector"))")"
query_writes_container="sum by (workload) ($(attribute_workload "$writes_vector"))"
query_writes_namespace="$(longhorn_volume "sum by (namespace) (label_replace(max by (volume, pvc_namespace, pvc) (longhorn_volume_write_throughput{pvc_namespace=~\"${ns_regex}\"}), \"namespace\", \"\$1\", \"pvc_namespace\", \"(.+)\"))")"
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
    # Même contrôle que pour le cluster : une réponse en erreur n'est pas une
    # absence de série.
    jq -e '.status == "success"' "$out" >/dev/null 2>&1 || {
      echo "ci-write-measurement: réponse Prometheus illisible pour $key ($input)" >&2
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
read_prom writes_container "$query_writes_container"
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

# Vide si la série du namespace est absente : une absence n'est pas un zéro.
namespace_bytes() { # namespace_bytes <namespace> -> octets écrits, ou vide
  jq -r --arg ns "$1" '
    [ (.data.result // [])[] | select(.metric.namespace == $ns) | .value[1] ]
    | if length == 0 then "" else (.[0] | tonumber) end
  ' "$WORK/writes_namespace.json"
}

# increase(...[Nd]) compte toute la fenêtre : les valeurs affichées en Go/jour
# et comparées aux bases d'un jour sont divisées par le nombre de jours.
per_day() { # per_day <octets sur la fenêtre> -> octets par jour
  awk -v bytes="${1:-0}" -v d="$days" 'BEGIN { printf "%.0f", bytes / d }'
}

go_format() { # go_format <octets> -> "12,34"
  awk -v bytes="${1:-0}" 'BEGIN { printf "%.2f", bytes / 1000000000 }' | tr '.' ','
}

go_day_cell() { # go_day_cell <octets sur la fenêtre, ou vide> -> "12,34" ou "aucune série"
  if [[ -z "$1" ]]; then
    printf 'aucune série'
  else
    go_format "$(per_day "$1")"
  fi
}

percent_of() { # percent_of <valeur> <base> -> "+8,7" ou "-49,8"
  awk -v v="${1:-0}" -v b="${2:-1}" 'BEGIN { printf "%+.1f", (v / b - 1) * 100 }' | tr '.' ','
}

total_bytes=0
measured=0
declare -A WRITES CONTAINER OOM EVICTIONS
for entry in "${WORKLOADS[@]}"; do
  IFS='|' read -r workload scale_set namespace <<<"$entry"
  raw="$(value_for writes "$workload")"
  WRITES["$workload"]="$raw"
  CONTAINER["$workload"]="$(value_for writes_container "$workload")"
  OOM["$workload"]="$(count_for oom "$workload")"
  EVICTIONS["$workload"]="$(count_for evictions "$workload")"
  if [[ -n "$raw" ]]; then
    total_bytes="$(awk -v a="$total_bytes" -v b="$raw" 'BEGIN { printf "%.0f", a + b }')"
    measured=$((measured + 1))
  fi
done
workload_count=${#WORKLOADS[@]}

has_no_volume() { # has_no_volume <workload> : sans volume déclaré et sans série
  [[ " ${NO_VOLUME_WORKLOADS[*]} " == *" $1 "* && -z "${WRITES[$1]:-}" ]]
}
# Les workloads dont une série est attendue.
expected=$workload_count
for workload in "${NO_VOLUME_WORKLOADS[@]}"; do
  if has_no_volume "$workload"; then expected=$((expected - 1)); fi
done

# Le total ne somme que les workloads qui ont une série : il n'est complet
# qu'avec tous ceux qui ont un volume. Un total partiel ne conclut « sous » une base que pour les
# workloads mesurés ; aucun workload mesuré = aucun verdict.
base_verdict() { # base_verdict <octets/jour> <base en octets> <au-dessus> <sous>
  if [[ "$measured" -eq 0 ]]; then
    printf 'non mesuré (aucune série)'
  elif awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'; then
    printf '%s' "$3"
  elif [[ "$measured" -lt "$expected" ]]; then
    printf '%s pour %s/%s workloads, non conclusif (les autres sans série)' "$4" "$measured" "$expected"
  else
    printf '%s' "$4"
  fi
}

reference_bytes=$((BASE_REFERENCE_GO * GO_BYTES))
ceiling_bytes=$((BASE_CEILING_GO * GO_BYTES))

# Contrôle de l'attribution : chaque workload mesuré doit tenir dans son
# namespace. L'écart en sens inverse est attendu : des scale sets qui ne font
# pas partie des cinq workloads logent dans les mêmes namespaces
# (`homelab-iac-pilot-arc` dans `arc-runners`, `agent-harness-agents-arc` dans
# `arc-runners-agent-harness`), donc le total par namespace dépasse le total
# par workload. L'attribution n'est PAS établie quand un workload dépasse son
# propre namespace, ni quand aucun workload n'est attribué alors que les
# namespaces écrivent (le nom du pod ne porte pas le scale set).
namespace_total=0
attribution_ok='établie'
for entry in "${WORKLOADS[@]}"; do
  IFS='|' read -r workload scale_set namespace <<<"$entry"
  ns_bytes="$(namespace_bytes "$namespace")"
  workload_bytes="${WRITES[$workload]:-}"
  if [[ -z "$ns_bytes" ]]; then
    # Un workload mesuré dont le namespace n'a aucune série : incohérent.
    [[ -n "$workload_bytes" ]] && attribution_ok='non établie'
    continue
  fi
  namespace_total="$(awk -v a="$namespace_total" -v b="$ns_bytes" 'BEGIN { printf "%.0f", a + b }')"
  if [[ -n "$workload_bytes" ]] &&
    awk -v a="$workload_bytes" -v b="$ns_bytes" 'BEGIN { exit !(a > b * 1.01) }'; then
    attribution_ok='non établie'
  fi
done
if [[ "$attribution_ok" == 'établie' ]]; then
  if awk -v a="$total_bytes" -v b="$namespace_total" 'BEGIN { exit !(a == 0 && b > 0) }'; then
    attribution_ok='non établie'
  elif awk -v a="$total_bytes" -v b="$namespace_total" 'BEGIN { exit !(a == 0 && b == 0) }'; then
    attribution_ok='aucune mesure'
  fi
fi

# La référence vaut pour chaque workload : le plus gros porte l'écart, le verdict
# nomme tous ceux qui dépassent. Le plafond vaut pour le total.
top_workload=''
top_day_bytes=0
over_reference=''
for entry in "${WORKLOADS[@]}"; do
  IFS='|' read -r workload scale_set namespace <<<"$entry"
  [[ -n "${WRITES[$workload]}" ]] || continue
  day_bytes="$(per_day "${WRITES[$workload]}")"
  if [[ -z "$top_workload" ]] || awk -v a="$day_bytes" -v b="$top_day_bytes" 'BEGIN { exit !(a > b) }'; then
    top_workload="$workload"
    top_day_bytes="$day_bytes"
  fi
  if awk -v a="$day_bytes" -v b="$reference_bytes" 'BEGIN { exit !(a > b) }'; then
    over_reference+="${over_reference:+, }$workload ($(go_format "$day_bytes"))"
  fi
done

now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
total_day_bytes="$(per_day "$total_bytes")"

# La provenance suit la source réelle : un fichier --input n'est pas une
# lecture du cluster et ne vaut pas preuve RUNTIME.
if [[ -n "$input" ]]; then
  source_line="- Source : fichier local \`$(basename "$input")\` (réponses Prometheus enregistrées, mode hors ligne \`--input\`). Ce n'est pas une lecture du cluster : ce rapport ne prouve rien au niveau RUNTIME."
  origin_line="- Valeurs non relues sur le cluster \`$cluster\` : elles valent ce que vaut le fichier."
else
  source_line="- Source : Prometheus (volumes Longhorn \`longhorn_volume_write_throughput\`, couche conteneur cAdvisor \`container_fs_writes_bytes_total\`, kube-state-metrics \`kube_pod_container_status_terminated_reason\` et \`kube_pod_status_reason\`), cluster \`$cluster\`, via le proxy de lecture \`scripts/kubectl-ro.sh\`."
  origin_line="- Aucune mesure physique de l'hôte : les valeurs viennent des métriques du cluster."
fi

render() {
  cat <<EOF
# Écritures CI, OOM et évictions — mesure PLT-935

- Fenêtre : $days jour(s) se terminant le $now
$source_line
$origin_line
- Écritures Longhorn : estimation (jauge relevée toutes les 30 s), seule mesure comparée aux bases, qui en viennent. Couche conteneur : mesure séparée, non additionnée (un double compte des mêmes octets n'est pas exclu).
- Écritures en Go/jour : volume de la fenêtre divisé par $days jour(s). 1 Go = 10^9 octets.

## Écritures, OOM et évictions par workload

| Workload | Scale set | Namespace | Écritures Longhorn (Go/jour) | Couche conteneur (Go/jour) | OOMKilled (fenêtre) | Évictions (fenêtre) |
| --- | --- | --- | --- | --- | --- | --- |
EOF
  for entry in "${WORKLOADS[@]}"; do
    IFS='|' read -r workload scale_set namespace <<<"$entry"
    cell="$(go_day_cell "${WRITES[$workload]}")"
    if has_no_volume "$workload"; then cell='sans volume (RAM)'; fi
    printf '| %s | `%s` | `%s` | %s | %s | %s | %s |\n' \
      "$workload" "$scale_set" "$namespace" "$cell" "$(go_day_cell "${CONTAINER[$workload]}")" "${OOM[$workload]}" "${EVICTIONS[$workload]}"
  done
  if [[ "$measured" -eq 0 ]]; then
    printf '\n**Total CI Longhorn : non mesuré** (aucun des %s workloads n\x27a de série sur la fenêtre)\n\n' "$workload_count"
  elif [[ "$measured" -lt "$expected" ]]; then
    printf '\n**Total CI Longhorn partiel (%s/%s workloads avec série) : %s Go/jour** (%s Go sur la fenêtre)\n\n' \
      "$measured" "$expected" "$(go_format "$total_day_bytes")" "$(go_format "$total_bytes")"
  else
    printf '\n**Total CI Longhorn (%s workloads) : %s Go/jour** (%s Go sur la fenêtre)\n\n' \
      "$workload_count" "$(go_format "$total_day_bytes")" "$(go_format "$total_bytes")"
  fi

  cat <<EOF
## Rappel des bases (PLT-885, reprises par PLT-935)

| Base | Valeur | Valeur comparée (Go/jour) | Écart | Verdict |
| --- | --- | --- | --- | --- |
| Référence, par workload | $BASE_REFERENCE_GO Go/jour | ${top_workload:-aucun workload} : $(go_format "$top_day_bytes") | $(percent_of "$top_day_bytes" "$reference_bytes") % | $(base_verdict "$top_day_bytes" "$reference_bytes" "au-dessus de la référence : $over_reference" 'sous la référence') |
| Plafond, total CI | $BASE_CEILING_GO Go/jour | total : $(go_format "$total_day_bytes") | $(percent_of "$total_day_bytes" "$ceiling_bytes") % | $(base_verdict "$total_day_bytes" "$ceiling_bytes" 'au-dessus du plafond' 'sous le plafond') |

## Contrôle des namespaces (référence)

| Namespace | Écritures Longhorn (Go/jour) |
| --- | --- |
EOF
  for entry in "${WORKLOADS[@]}"; do
    IFS='|' read -r workload scale_set namespace <<<"$entry"
    printf '| `%s` | %s |\n' "$namespace" "$(go_day_cell "$(namespace_bytes "$namespace")")"
  done
  cat <<EOF

Attribution par workload : $attribution_ok. Les namespaces \`arc-runners\` et
\`arc-runners-agent-harness\` hébergent aussi des scale sets qui ne sont pas l'un des cinq workloads
mesurés (\`homelab-iac-pilot-arc\`, \`agent-harness-agents-arc\`,
\`agent-harness-sentinel-arc\`) : le total par namespace dépasse
donc le total par workload, c'est attendu. L'attribution n'est pas établie quand un workload
dépasse son propre namespace, ni quand aucun workload n'est attribué alors que les namespaces
écrivent (le nom du pod ne porte pas le scale set) : les valeurs par namespace font alors foi.

Un « aucune série » (workload ou namespace) est l'absence de série sur la fenêtre, pas un zéro mesuré. Un zéro est un zéro
observé.

## Requêtes

\`\`\`
$query_writes_workload
$query_writes_namespace
$query_writes_container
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
