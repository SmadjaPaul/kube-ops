#!/usr/bin/env bash
# PLT-717 : rapport d'usage agrégé de Matrix sur 30 jours (lot statique).
#
# PLT-269 doit décider si Matrix reste justifié (au moins deux membres et un
# agent actifs sur 30 jours) ; ce script rend la décision reproductible : même
# instantané => même rapport, sans réseau, sans cluster, sans secret, sans
# contenu de message et sans identifiant de compte dans la sortie.
#
# Entrée : un instantané JSON local (contrat v1) produit par une source
# autorisée — voir docs/operations/matrix-usage-report.md. Le script ne lit que
# ce fichier.
# Usage : bash scripts/matrix-usage-report.sh --input FILE [--window-days N]
#         [--end YYYY-MM-DDTHH:MM:SSZ] [--min-members N] [--min-agents N]
# Options : --input (instantané ; "-" lit stdin), --window-days (30), --end
# (fin de fenêtre ; défaut : fin de l'instantané), --min-members (2), --min-agents (1).
# Sortie : compteurs agrégés, une ligne CHECK par contrôle, puis
# MATRIX_USAGE=PASS|FAIL|NOT_PROVEN|BLOCKED ; code 0 critère atteint, 1 critère
# non atteint (données complètes), 2 données insuffisantes ou usage invalide.
set -euo pipefail

readonly SCHEMA="kube-ops/matrix-usage-snapshot/v1"
window_days=30
min_members=2
min_agents=1
input_file=""
end_override=""

warn() { echo "matrix-usage-report: $*" >&2; }
usage() { echo "usage: matrix-usage-report.sh --input FILE [--window-days N] [--end ISO] [--min-members N] [--min-agents N]"; }
die_usage() { warn "$*"; usage >&2; exit 2; }
blocked() { warn "$1"; echo "MATRIX_USAGE=BLOCKED reason=$1"; exit 2; }
is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }
to_epoch() { # ISO strict -> epoch ; vide si illisible
  local ts=$1
  [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || { printf ''; return 0; }
  date -u -d "$ts" +%s 2>/dev/null || printf ''
}
to_iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --input) [ "$#" -ge 2 ] || die_usage "--input needs a file"; input_file=$2; shift 2 ;;
    --window-days) [ "$#" -ge 2 ] || die_usage "--window-days needs a number"; window_days=$2; shift 2 ;;
    --end) [ "$#" -ge 2 ] || die_usage "--end needs a timestamp"; end_override=$2; shift 2 ;;
    --min-members) [ "$#" -ge 2 ] || die_usage "--min-members needs a number"; min_members=$2; shift 2 ;;
    --min-agents) [ "$#" -ge 2 ] || die_usage "--min-agents needs a number"; min_agents=$2; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) die_usage "unknown argument: $1" ;;
  esac
done
[[ -n "$input_file" ]] || die_usage "--input is required"
is_uint "$window_days" || die_usage "--window-days must be a non-negative integer"
is_uint "$min_members" || die_usage "--min-members must be a non-negative integer"
is_uint "$min_agents" || die_usage "--min-agents must be a non-negative integer"
command -v jq >/dev/null || { warn "jq is required"; exit 2; }

if [[ "$input_file" == "-" ]]; then snapshot="$(cat)" || blocked "unreadable_snapshot"; else
  [[ -r "$input_file" ]] || blocked "unreadable_snapshot"
  snapshot="$(cat -- "$input_file")" || blocked "unreadable_snapshot"
fi
jq . >/dev/null 2>&1 <<<"$snapshot" || blocked "invalid_json"

# Les champs du contrat, un par ligne : le rapport n'en garde que des compteurs.
mapfile -t fields < <(jq -r '.schema // "", .source // "", .generated_at // "",
  (.window.start? // ""), (.window.end? // ""), (.complete // false),
  (.classification.source? // ""), (.classification.complete? // false),
  (.accounts | type)' <<<"$snapshot")
source="${fields[1]}"
snap_start="${fields[3]}"
snap_end="${fields[4]}"
class_source="${fields[6]}"
[[ "${fields[0]}" == "$SCHEMA" ]] || blocked "unknown_schema"
[[ "$source" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || blocked "invalid_source"
[[ -z "$class_source" || "$class_source" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || blocked "invalid_source"
[[ "${fields[8]}" == "array" ]] || blocked "invalid_contract"

snap_start_epoch="$(to_epoch "$snap_start")"
snap_end_epoch="$(to_epoch "$snap_end")"
[[ -n "$snap_start_epoch" && -n "$snap_end_epoch" ]] || blocked "invalid_window"
[[ -n "$(to_epoch "${fields[2]}")" ]] || blocked "invalid_generated_at"
[[ "$snap_start_epoch" -lt "$snap_end_epoch" ]] || blocked "invalid_window"
if [[ -n "$end_override" ]]; then
  req_end_epoch="$(to_epoch "$end_override")"
  [[ -n "$req_end_epoch" ]] || die_usage "--end must be YYYY-MM-DDTHH:MM:SSZ"
else
  req_end_epoch=$snap_end_epoch
fi
req_start_epoch=$((req_end_epoch - window_days * 86400))

# Fenêtre demandée couverte par celle de l'instantané, sinon la période n'est pas prouvée.
window_status=PASS
window_reason=covered
[[ "$snap_start_epoch" -le "$req_start_epoch" ]] || { window_status=FAIL; window_reason=snapshot_window_too_short; }
[[ "$snap_end_epoch" -ge "$req_end_epoch" ]] || { window_status=FAIL; window_reason=snapshot_window_stale; }

# Comptage agrégé : un compte distinct par identifiant, actif s'il a une activité dans la fenêtre.
counters="$(jq -r --argjson start "$req_start_epoch" --argjson end "$req_end_epoch" '
  def epoch: try fromdateiso8601 catch null;
  (if (.accounts|type)=="array" then .accounts else [] end) as $rows
  | [$rows[] | if type=="object" then . else {} end] as $objs
  | [$objs[] | . as $r | (if ($r.last_seen|type)=="string" then ($r.last_seen|epoch) else null end) as $ts
      | {id: (if ($r.id|type)=="string" then $r.id else "" end), kind: (if ($r.kind|type)=="string" then $r.kind else "unknown" end), ts: $ts,
         bad: ((if ($r.id|type)=="string" then (($r.id|length)==0) else true end)
            or (if ($r|has("kind")) then (($r.kind|type)!="string") else false end)
            or (if $r.last_seen==null then false
                else (if ($r.last_seen|type)=="string" then ($ts==null) else true end) end))}] as $norm
  | ($norm|map(select(.bad|not))) as $good
  | ($good|group_by(.id)|map({id: .[0].id,
      kind: (if (map(.kind)|map(select(.=="human"))|length)>0 then "human"
             elif (map(.kind)|map(select(.=="agent"))|length)>0 then "agent" else "unknown" end),
      ts: (map(.ts)|map(select(.!=null))|max)})) as $uniq
  | ($uniq|map(select(.ts!=null)|select(.ts>=$start)|select(.ts<=$end))) as $active
  | ($active|map(select(.kind=="human"))|length) as $human
  | ($active|map(select(.kind=="agent"))|length) as $agent
  | [$uniq|length, ($active|length), $human, $agent, (($active|length)-$human-$agent),
     ($uniq|map(select(.ts==null))|length),
     ($uniq|map(select(.ts!=null)|select(.ts<$start))|length),
     ($uniq|map(select(.ts!=null)|select(.ts>$end))|length),
     ($norm|map(select(.bad))|length), (($good|length)-($uniq|length))] | @tsv
' <<<"$snapshot")" || blocked "invalid_snapshot"
IFS=$'\t' read -r accounts active human agent unknown no_date outside future malformed duplicates <<<"$counters" ||
  blocked "invalid_snapshot"
for value in "$accounts" "$active" "$human" "$agent" "$unknown" "$no_date" "$outside" "$future" "$malformed" "$duplicates"; do
  is_uint "$value" || blocked "invalid_snapshot"
done

# Données complètes : instantané non tronqué et lignes toutes exploitables.
data_status=PASS
data_reason=complete
[[ "${fields[5]}" == "true" ]] || { data_status=FAIL; data_reason=incomplete_snapshot; }
[[ "$data_status" == PASS && "$malformed" -gt 0 ]] && { data_status=FAIL; data_reason=malformed_rows; }

# Distinction humain/agent : seulement si la source l'a autorisée et si chaque
# compte actif est classé. Sinon le rapport le dit et ne tranche pas.
split_status=PASS
split_reason=classified
[[ "${fields[7]}" == "true" && -n "$class_source" && "$class_source" != "none" && "$class_source" != "unknown" ]] ||
  { split_status=FAIL; split_reason=classification_unavailable; }
[[ "$split_status" == PASS && "$unknown" -gt 0 ]] && { split_status=FAIL; split_reason=unclassified_active_account; }

members_status=NOT_PROVEN
agents_status=NOT_PROVEN
if [[ "$window_status" == PASS && "$data_status" == PASS && "$split_status" == PASS ]]; then
  if [[ "$human" -ge "$min_members" ]]; then members_status=PASS; else members_status=FAIL; fi
  if [[ "$agent" -ge "$min_agents" ]]; then agents_status=PASS; else agents_status=FAIL; fi
fi
verdict=NOT_PROVEN
rc=2
if [[ "$members_status" == PASS && "$agents_status" == PASS ]]; then verdict=PASS; rc=0; fi
if [[ "$members_status" == FAIL || "$agents_status" == FAIL ]]; then verdict=FAIL; rc=1; fi

printf 'MATRIX_USAGE_REPORT schema=%s source=%s classification=%s generated_at=%s\n' "$SCHEMA" "$source" "$class_source" "${fields[2]}"
printf 'MATRIX_USAGE_WINDOW days=%s start=%s end=%s snapshot_start=%s snapshot_end=%s\n' "$window_days" "$(to_iso "$req_start_epoch")" "$(to_iso "$req_end_epoch")" "$snap_start" "$snap_end"
printf 'MATRIX_USAGE_COUNTS accounts=%s active=%s human=%s agent=%s unknown=%s no_date=%s outside=%s future=%s malformed=%s duplicates=%s\n' "$accounts" "$active" "$human" "$agent" "$unknown" "$no_date" "$outside" "$future" "$malformed" "$duplicates"
printf 'CHECK matrix-usage-window %s reason=%s\n' "$window_status" "$window_reason"
printf 'CHECK matrix-usage-data %s reason=%s\n' "$data_status" "$data_reason"
printf 'CHECK matrix-usage-split %s reason=%s\n' "$split_status" "$split_reason"
printf 'CHECK matrix-usage-members %s active=%s required=%s\n' "$members_status" "$human" "$min_members"
printf 'CHECK matrix-usage-agents %s active=%s required=%s\n' "$agents_status" "$agent" "$min_agents"
printf 'MATRIX_USAGE=%s\n' "$verdict"
exit "$rc"
