#!/usr/bin/env bash
# PLT-691 : coupe-circuit déterministe de l'admission Pi, dépôt par dépôt (mandat Pi du 30/11, point 2).
#
# Deux sources séparées :
#   - la politique (GitOps, chemin réservé, merge de Paul) : scripts/optio/pi-breaker-policy.json
#     et l'admission scripts/optio/pi-release.json ; ce script ne les modifie jamais ;
#   - l'état opérationnel (hors Git, namespace optio-guard) : les suspensions, écrites par le CronJob
#     pi-breaker seul, et les levées, écrites par Paul seul. Le script ne fait que les lire et calculer
#     le nouvel état ; le dispatcher ne l'écrit jamais.
#
# Règles (seuils dans la politique) :
#   - un événement d'une sorte « immediate » (violation de sécurité, 429 non reconnu, régression de
#     qualité) suspend le dépôt aussitôt ;
#   - « consecutive_failures » échecs fonctionnels de suite (sortes neutres ignorées) suspendent ;
#   - « window.max_failures » échecs fonctionnels parmi les « window.size » derniers événements
#     non neutres suspendent.
# Une suspension ne se lève que par une levée de Paul (lift_by) postérieure au début de la
# suspension. Supprimer l'état ne lève rien : la suspension est recalculée depuis les événements
# postérieurs à la dernière levée valide. Le script ne retire jamais une suspension autrement,
# et ne fait jamais qu'ôter des dépôts de l'admission (jamais en ajouter).
#
# Usage :
#   pi-breaker.sh evaluate --events FILE --now ISO8601 --state FILE [--lifts FILE] [--policy FILE]
#       écrit le nouvel état JSON sur stdout ;
#   pi-breaker.sh filter --admit FILE --state FILE
#       écrit la sous-liste admise (admit moins les dépôts suspendus) sur stdout.
#
# Entrées :
#   --events  [{"repo","task_id","finished_at","observed_at"?,"kind","source","detail"}] ; un événement
#             compte s'il est fini ou constaté après la dernière levée. observed_at = date du premier
#             constat, stable, >= finished_at, obligatoire pour un constat tardif. Sources que le worker
#             n'écrit pas (état Optio, checks GitHub, décision de pi-merge.sh, garde Pi) ;
#   --state   {"schema":1,"suspended":{"<dépôt>":{"since","rule","reason","tasks"}}} ; obligatoire :
#             un état perdu ne vaut jamais « aucune suspension » (initialisation : {"schema":1,"suspended":{}}) ;
#   --lifts   {"schema":1,"lifts":[{"repo","at","by"}]} ; absent : aucune levée ;
#   --admit   tableau de noms de dépôts (pi.admit de pi-release.json).
# Échec fermé : toute entrée illisible, sorte d'événement inconnue ou horodatage invalide donne le
# code 2 sans état ; « filter » écrit alors [] (aucun dépôt admis sur Pi).
# Codes de retour : 0 succès, 2 usage ou entrée invalide.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mode=${1:-}
[ "$#" -gt 0 ] && shift
policy="$script_dir/pi-breaker-policy.json" events="" state="" lifts="" now="" admit=""

die() {
  [ "$mode" = filter ] && echo '[]'
  echo "optio-pi-breaker: $*" >&2
  exit 2
}

case "$mode" in evaluate|filter) ;; *) die "usage: pi-breaker.sh evaluate|filter [options]" ;; esac
while [ "$#" -gt 0 ]; do
  case "$1" in
    --policy|--events|--state|--lifts|--now|--admit)
      [ "$#" -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --policy) policy=$2 ;; --events) events=$2 ;; --state) state=$2 ;;
        --lifts) lifts=$2 ;; --now) now=$2 ;; --admit) admit=$2 ;;
      esac
      shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done
command -v jq >/dev/null || die "jq is required"

readonly TS='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
# Pour jq (Oniguruma), « $ » accepte un saut de ligne final : ancres \A et \z, jamais ^ et $.
readonly TS_JQ='\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z'
readonly REPO_JQ='\A[a-z0-9][a-z0-9._-]*\z'
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Lit un fichier JSON facultatif ; absent : valeur par défaut ; présent mais illisible : refus.
load() { # load <fichier> <défaut> <sortie>
  if [ -z "$1" ]; then printf '%s\n' "$2" >"$3"
  # Exactement un document JSON : des pages concaténées ou un fichier vide sont refusés.
  elif [ -r "$1" ] && jq -se 'if length == 1 then .[0] else error("one JSON document expected") end' \
    "$1" >"$3" 2>/dev/null; then :
  else die "unreadable JSON: $1"; fi
}

[ -n "$state" ] || die "--state required (a missing state never means no suspension)"
load "$state" 'null' "$work/state.json"
jq -e --arg ts "$TS_JQ" --arg repo "$REPO_JQ" '
  .schema == 1 and (.suspended | type == "object")
  and all(.suspended | to_entries[]; (.key | test($repo))
      and (.value.since | type == "string" and test($ts)))
' "$work/state.json" >/dev/null || die "invalid state"

if [ "$mode" = filter ]; then
  [ -n "$admit" ] || die "--admit required"
  load "$admit" '[]' "$work/admit.json"
  jq -e 'type == "array" and all(.[]; type == "string")' "$work/admit.json" >/dev/null || die "invalid admit list"
  jq -c --slurpfile s "$work/state.json" \
    '[.[] | select((ascii_downcase) as $n | $s[0].suspended | has($n) | not)]' "$work/admit.json"
  exit 0
fi

[ -n "$events" ] || die "--events required"
[[ "$now" =~ $TS ]] || die "--now must be UTC ISO 8601 (YYYY-MM-DDTHH:MM:SSZ)"
load "$policy" 'null' "$work/policy.json"
load "$events" 'null' "$work/events.json"
load "$lifts" '{"schema":1,"lifts":[]}' "$work/lifts.json"

jq -e --arg ts "$TS_JQ" --arg repo "$REPO_JQ" '
  def kinds: type == "array" and length > 0 and all(.[]; type == "string");
  def posint: type == "number" and . >= 1 and . == floor;
  .schema == 1 and (.immediate | kinds) and (.functional | kinds) and (.neutral | kinds)
  and (.success | kinds) and (.lift_by | kinds) and (.success_sources | kinds)
  and (.consecutive_failures | posint) and (.window.size | posint) and (.window.max_failures | posint)
  and (.window.max_failures <= .window.size)
  # PLT-958 : âge maximal (jours) d une tâche pour les règles de suite et de fenêtre ; facultatif.
  and (if has("max_age_days") then (.max_age_days | posint) else true end)
  and ((.immediate + .functional + .neutral + .success) | length == (unique | length))
  and (if has("admission_rejections") then
    (.neutral | index("admission_rejected") != null)
    and (.admission_rejections | type == "array"
      and all(.[]; (.repo | type == "string" and test($repo))
        and (.task_id | type == "string" and test("\\A[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\\z"))
        and (.created_at | type == "string" and test($ts)))
      and (length == (unique_by(.task_id) | length)))
  else true end)
' "$work/policy.json" >/dev/null || die "invalid policy (kinds must be disjoint, thresholds >= 1)"

jq -e --arg ts "$TS_JQ" --arg repo "$REPO_JQ" '
  .schema == 1 and (.lifts | type == "array")
  and all(.lifts[]; (.repo | type == "string" and (ascii_downcase | test($repo)))
      and (.at | type == "string" and test($ts))
      and (.by | type == "string" and (explode | all(. >= 32 and . != 127))))
' "$work/lifts.json" >/dev/null || die "invalid lifts"

jq -e --arg ts "$TS_JQ" --arg repo "$REPO_JQ" --slurpfile p "$work/policy.json" '
  ($p[0] | .immediate + .functional + .neutral + .success) as $known
  | type == "array"
  and all(.[]; (.repo | type == "string" and (ascii_downcase | test($repo)))
      and (.task_id | type == "string" and length > 0 and (explode | all(. >= 32 and . != 127)))
      and (.finished_at | type == "string" and test($ts))
      and (.source | type == "string" and length > 0 and (explode | all(. >= 32 and . != 127)))
      # observed_at : date du premier constat, stable d un passage à l autre, jamais avant la fin.
      and ((.observed_at // .finished_at) | type == "string" and test($ts))
      and ((.observed_at // .finished_at) >= .finished_at)
      and (.kind | type == "string") and (.kind as $k | $known | index($k) != null))
' "$work/events.json" >/dev/null || die "invalid events (unknown kind, repo or timestamp)"

# Les horodatages ont tous la même forme UTC : l'ordre des chaînes est l'ordre du temps.
jq -S --arg now "$now" --slurpfile p "$work/policy.json" --slurpfile s "$work/state.json" \
  --slurpfile l "$work/lifts.json" '
  $p[0] as $pol | $s[0].suspended as $prev
  | (map(.repo |= ascii_downcase | .seen = ([.finished_at, (.observed_at // .finished_at)] | max))) as $events
  # PLT-958 : borne d âge des règles de suite et de fenêtre (finie avant : ignorée) ; absente : aucune borne.
  | (if $pol | has("max_age_days") then ($now | fromdateiso8601) - $pol.max_age_days * 86400 | todateiso8601 else "" end) as $cutoff
  # Dernière levée valide par dépôt : signée par un login autorisé, jamais dans le futur.
  | ([$l[0].lifts[] | select(.by as $b | $pol.lift_by | index($b) != null) | select(.at <= $now)
      | .repo |= ascii_downcase] | group_by(.repo) | map({key: .[0].repo, value: (map(.at) | max)})
     | from_entries) as $lift
  | def isfunc: .kind as $k | $pol.functional | index($k) != null;
    def judge($repo):
      ($lift[$repo] // "") as $base
      # Filtre de levée en premier (sur la date de constat), dédoublonnage ensuite : une violation
      # constatée après la levée compte, même si la tâche avait une entrée plus ancienne.
      | [$events[] | select(.repo == $repo and .seen > $base)
         | select(.kind as $k | $pol.neutral | index($k) == null)
         # Une tâche finie avant la borne d âge ne compte plus, sauf une sorte immédiate (violation, quota inconnu).
         | select(.finished_at >= $cutoff or (.kind as $k | $pol.immediate | index($k) != null))
         # Un succès ne compte que venu d une source de confiance (merge prouvé) ; sinon ignoré.
         | select((.kind as $k | $pol.success | index($k) == null)
                  or (.source as $s | $pol.success_sources | index($s) != null))
         # Une exécution compte une seule fois comme échec fonctionnel, quelle que soit la sorte.
         | .class = (if (.kind as $k | $pol.functional | index($k) != null) then "functional" else .kind end)]
      # Une exécution = (tâche, finished_at) : une reprise sous le même task_id finit à une autre date et
      # compte à nouveau ; deux sortes fonctionnelles de la même exécution ne comptent qu une fois.
      | group_by(.task_id, .finished_at, .class) | map(sort_by(.seen) | first)
      # Une exécution à la fois en échec et en succès : le succès est écarté (le doute va à la suspension).
      | ([.[] | select(.class == "functional") | [.task_id, .finished_at]]) as $failed
      | map(select((.kind as $k | $pol.success | index($k) != null) and ([.task_id, .finished_at] as $r | $failed | index([$r]) != null) | not))
      | sort_by(.finished_at, .task_id) as $seq
      | ([$seq[] | select(.kind as $k | $pol.immediate | index($k) != null)] | last) as $imm
      # Tous les points de la séquence comptent : un succès ultérieur ne fait pas oublier un seuil atteint.
      | $pol.consecutive_failures as $t | $pol.window.size as $w
      | ([range(0; ($seq | length) - $t + 1) as $i | $seq[$i:$i + $t] | select(all(.[]; isfunc))]
         | first // []) as $run
      | ([range(0; ([($seq | length) - $w + 1, 1] | max)) as $i | $seq[$i:$i + $w] | map(select(isfunc))
          | select(length >= $pol.window.max_failures)] | first // []) as $win
      | if $imm != null then
          {rule: "immediate", reason: "\($imm.kind) (\($imm.source // "?"))", tasks: [$imm.task_id]}
        elif ($run | length) >= $pol.consecutive_failures then
          {rule: "consecutive", reason: "\($run | length) échecs fonctionnels de suite", tasks: [$run[].task_id]}
        elif ($win | length) > 0 then
          {rule: "window", reason: "\($win | length) échecs sur les \($pol.window.size) derniers", tasks: [$win[].task_id]}
        else null end;
  ([$prev | keys[]] + [$events[].repo] | unique) as $repos
  | {schema: 1, suspended: ([$repos[] as $r
      | ($prev[$r] // null) as $old
      # Une suspension ne tombe que par une levée valide postérieure à son début.
      | (if $old != null and (($lift[$r] // "") <= $old.since) then $old else null end) as $kept
      | (if $kept != null then $kept
         else (judge($r) | if . == null then null else . + {since: $now} end) end) as $now_state
      | select($now_state != null) | {key: $r, value: $now_state}] | from_entries)}
' "$work/events.json" >"$work/next.json" || die "evaluation failed"
cat "$work/next.json"
