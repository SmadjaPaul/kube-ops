#!/usr/bin/env bash
# PLT-718 : rapport déterministe de l'entonnoir Linear et des motifs d'exclusion.
#
# Relit l'export et la sortie du sélecteur sans rejouer ses règles. Les motifs
# inconnus restent distincts. Lecture seule : aucun appel réseau, écriture ni secret.
#
# Usage : bash scripts/optio/linear-funnel-report.sh --linear FILE
#          [--selection FILE] [--limit N] [--format json|markdown]
# --linear FILE     export Linear (JSON) : data.issues.nodes, issues.nodes ou
#                    une liste ; pageInfo.hasNextPage dit si la pagination est
#                    épuisée. --selection FILE : sortie de
#                    scripts/optio/select-actions.sh. --limit N : fenêtre d'intake
#                    (50 par défaut). --format FORMAT : json (défaut) ou markdown.
# Codes de retour : 0 succès, 2 usage ou entrée invalide.
set -euo pipefail

readonly DEFAULT_LIMIT=50
readonly INTAKE_LABEL="wip:optio"

die() { echo "optio-linear-funnel: $*" >&2; exit 2; }

linear_file=""
selection_file=""
limit=$DEFAULT_LIMIT
format="json"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --linear) [ "$#" -ge 2 ] || die "--linear needs a value"; linear_file=$2; shift 2 ;;
    --selection) [ "$#" -ge 2 ] || die "--selection needs a value"; selection_file=$2; shift 2 ;;
    --limit) [ "$#" -ge 2 ] || die "--limit needs a value"; limit=$2; shift 2 ;;
    --format) [ "$#" -ge 2 ] || die "--format needs a value"; format=$2; shift 2 ;;
    -h | --help)
      echo "usage: optio/linear-funnel-report.sh --linear FILE [--selection FILE] [--limit N] [--format json|markdown]"; exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ -n "$linear_file" ] || die "--linear is required"
case "$limit" in '' | *[!0-9]*) die "--limit must be a non-negative integer" ;; esac
case "$format" in json | markdown) ;; *) die "--format must be json or markdown" ;; esac
[ -r "$linear_file" ] || die "cannot read --linear file: $linear_file"
jq . "$linear_file" >/dev/null 2>&1 || die "invalid JSON in --linear file: $linear_file"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
selection_input="$tmp/selection.json"
if [ -n "$selection_file" ]; then
  [ -r "$selection_file" ] || die "cannot read --selection file: $selection_file"
  jq . "$selection_file" >/dev/null 2>&1 || die "invalid JSON in --selection file: $selection_file"
  selection_input="$selection_file"
else
  printf 'null\n' >"$selection_input"
fi

IFS= read -r -d '' jq_program <<'JQ' || true
def norm_labels:
  (if type == "array" then . elif type == "object" then (if (.nodes | type) == "array" then .nodes else [] end)
   elif type == "string" then [.] else [] end)
  | map(if type == "string" then . else ((.name // "") | tostring) end) | map(select(length > 0));

def norm_state:
  (if type == "object" then (.type // .name // "") elif type == "string" then . else "" end)
  | if type == "string" then ascii_downcase else "" end;

def rel_type: (ascii_downcase | gsub("[^a-z]"; ""));

def finished_state: (. == "completed" or . == "cancelled" or . == "canceled" or . == "done");

def has_assignee:
  (if (.assignee? | type) == "object" then ((.assignee.name // .assignee.id // .assignee.email // "") | tostring)
   elif (.assignee? | type) == "string" then .assignee else "" end) | length > 0;

# Les dépendances bloquantes, comme scripts/optio/select-actions.sh : une
# relation blockedBy, ou une relation entrante blocks.
def blockers_of:
  (((.relations? // {}).nodes? // []) | if type == "array" then . else [] end) as $rel
  | (((.inverseRelations? // {}).nodes? // []) | if type == "array" then . else [] end) as $inv
  | ((.blockers? // []) | if type == "array" then . else [] end) as $explicit
  | ($explicit
     + [$rel[] | select(((.type // "") | rel_type) == "blockedby") | (.relatedIssue // empty)]
     + [$inv[] | select(((.type // "") | rel_type) as $t | ($t == "blocks" or $t == "blockedby")) | (.issue // .relatedIssue // empty)])
  | map(select(type == "object") | {identifier: ((.identifier // .id // "") | tostring), state: (.state | norm_state)});

# Le dépôt est lu dans la ligne « Dépôt: <nom> », comme le script de sélection.
def repo_of:
  [split("\n")[] | [match("^\\s*dépôt\\s*:\\s*([A-Za-z0-9._-]*[A-Za-z0-9_-])[ \\t]*[.,;:!]*\\s*$"; "i")] | .[0] // empty | .captures[0].string] | .[0] // "";

def norm_ticket:
  (.description // "" | tostring) as $d
  | {identifier: ((.identifier // .id // "") | tostring), description: $d, state: ((.state // .status) | norm_state), labels: (.labels | norm_labels),
     assigned: has_assignee, blockers: blockers_of, repo: ($d | repo_of)};

# Les motifs d'exclusion reconnus : ceux que le script de sélection écrit. Un
# motif inconnu n'est rangé dans aucun motif connu, il est compté à part.
def motif_of:
  (.reason // "" | tostring | ascii_downcase) as $r
  | if ($r | test("^assign")) then "assigné"
    elif ($r | test("^bloqué par un ticket")) then "bloqué par un ticket non terminé"
    elif ($r | test("^label interdit")) then "label interdit"
    elif ($r | test("^label en attente")) then "label en attente"
    elif ($r | test("^description sans ligne dépôt")) then "dépôt absent"
    elif ($r | test("^plusieurs dépôts désignés")) then "dépôt ambigu"
    elif ($r | test("^dépôt non configuré")) then "dépôt non admis"
    elif ($r | test("^zone interdite citée")) then "zone interdite"
    elif ($r | test("^tentatives épuisées")) then "tentatives épuisées"
    elif ($r | test("^travail existant")) then "travail existant"
    else null end;

def count_by: group_by(.) | map({key: (.[0] | tostring), value: length}) | from_entries;

# Entrées, dédoublonnage, populations.
($L[0] // {}) as $L0
| (if ($L0 | type) == "array" then {nodes: $L0} elif ($L0 | type) == "object" then (if ($L0.data | type) == "object" then ($L0.data.issues // null) elif ($L0.issues | type) == "object" then $L0.issues elif ($L0.issues | type) == "array" then {nodes: $L0.issues} else null end) else null end) as $raw
| (if ($raw | type) == "object" then (if ($raw.nodes | type) == "array" then $raw.nodes else [] end) elif ($raw | type) == "array" then $raw else [] end) as $nodes
| (if ($raw | type) == "object" and ($raw.pageInfo | type) == "object" then $raw.pageInfo else null end) as $page
| [$nodes[] | norm_ticket] as $tickets
| ([$tickets[] | select(.identifier == "")] | length) as $anon
| ([$tickets[] | select(.identifier != "")]) as $named
| ($named | group_by(.identifier)) as $groups
| ($groups | map(.[0])) as $unique
| ($groups | map(select(length > 1) | {identifier: .[0].identifier, occurrences: length})) as $dups
| ($unique | map(select((.state | finished_state) | not))) as $open
| ($open | map(select(.state == "backlog" or .state == "unstarted"))) as $scope
| ($scope | map(select((.labels | index($label)) != null))) as $universe
| ($scope | map(.labels[]) | count_by) as $by_label
| ($scope | map(select(.assigned)) | length) as $assigned
| ($scope | map(select(.assigned | not)) | length) as $unassigned
| ($scope | map(select(([.blockers[] | select((.state | finished_state) | not)] | length) > 0))) as $blocked
| ($blocked | map((.blockers[] | select((.state | finished_state) | not) | .identifier)) | count_by) as $by_blocker
| ($scope | map(select(.repo != "") | .repo) | count_by) as $by_repo
| ($scope | map(select(.repo == "")) | length) as $no_repo
| ($open | map(select(.state == "")) | length) as $unknown_state

# Sélection : motifs connus, motifs inconnus, tickets hors export.
| (if ($page | type) == "object" and ($page.hasNextPage | type) == "boolean" then $page.hasNextPage else null end) as $has_next
| ($S[0] // null) as $selection
| (if ($selection | type) == "object" and all(["create_tasks", "create_reviews", "create_fixes", "skipped"][]; . as $k | ($selection[$k] | type) == "array") then $selection else null end) as $S0
| (if ($S0 | type) == "object" then true else false end) as $has_selection
| (if ($S0 | type) == "object" then ($S0.skipped // []) else [] end) as $skipped
| (if ($S0 | type) == "object" then ($S0.create_tasks // []) else [] end) as $tasks
| (if ($S0 | type) == "object" then ($S0.create_reviews // []) else [] end) as $reviews
| (if ($S0 | type) == "object" then ($S0.create_fixes // []) else [] end) as $fixes
| ($skipped | map({id: ((.id // "") | tostring), raison: ((.reason // "") | tostring),
                    regle: (if ((.rule // "") | length) == 0 then null else .rule end), motif: motif_of})) as $sk
| (([$tasks[] | {kind: "task", id: (.identifier // .id // "" | tostring)}]
   + [$reviews[] | {kind: "review", id: (.identifier // .id // "" | tostring)}]
   + [$fixes[] | {kind: "fix", id: (.identifier // .id // "" | tostring)}]) | map(select(.id != ""))) as $action_refs
| ($action_refs | map(.id) | unique) as $action_ids
| ($action_refs | group_by(.id) | map(select((map(.kind) | unique | length) > 1) | .[0].id)) as $overlaps
| ($tasks | map(.identifier // .id // "" | tostring) | unique) as $task_ids
| ($sk | group_by(.id) | map(select((map(.raison) | unique | length) > 1) | .[0].id)) as $bad_skips
| (($bad_skips + $overlaps + ($action_ids - ($action_ids - ($sk | map(.id) | unique)))) | unique) as $conflicts
| ($sk | unique_by(.id) | map(select(.id as $id | ($conflicts | index($id)) == null))) as $sk_unique
| ($sk_unique | map(select(.motif != null))) as $refused
| ($sk_unique | map(select(.motif == null))) as $unknown
| ($unique | map(.identifier) | map({(.): 1}) | add // {}) as $iset
| ($universe | map(.identifier) | map({(.): 1}) | add // {}) as $uset
| ($refused | map(select((.id as $x | $uset[$x]) != null))) as $refused_in
| ($unknown | map(select((.id as $x | $uset[$x]) != null))) as $unknown_in
| ($task_ids | map(select(($uset[.] // null) == null))) as $tasks_out
| ($action_ids | map(select(($uset[.] // null) == null))) as $actions_out
| (($universe | map(.identifier) | unique) - ($action_ids + ($sk_unique | map(.id)) | unique)) as $unaccounted
| ($sk | map(select((.id as $x | $iset[$x]) == null)) | map({id: .id, motif: .motif}) | sort_by(.id)) as $hors_export
| ($refused_in | group_by(.motif) | map({motif: .[0].motif, regle: .[0].regle, count: length, tickets: (map(.id) | sort)}) | sort_by([(-.count), .motif])) as $by_motif
| ($unknown_in | map({id: .id, raison: .raison}) | sort_by(.id)) as $unknown_list
| (if $has_selection and $has_next == false and ($actions_out | length) == 0 and ($conflicts | length) == 0 and ($unaccounted | length) == 0 then (($universe | length) - ($refused_in | length) - ($unknown_in | length)) else null end) as $admissibles

# Couverture, alertes, rapport.
| (if $has_next == true then {complete: false, motif: "page suivante non lue"}
   elif $has_next == false then {complete: true, motif: "pagination épuisée"}
   else {complete: null, motif: "couverture non mesurée (export sans pageInfo)"} end) as $cov
| ($cov + {limite_intake: $limit, dans_la_vue: ($universe | length), vue_tronquee: (if $has_next == null then (($universe | length) >= $limit) else $has_next end)}) as $coverage
| ([]
   + (if ($scope | length) == 0 then ["file_vide"] else [] end) + (if (($scope | length) > 0 and ($universe | length) == 0) then ["vue_intake_vide"] else [] end)
   + (if (($universe | length) > 0 and $admissibles == 0) then ["aucun_admissible"] else [] end) + (if $has_next == true then ["couverture_incomplete"] else [] end)
   + (if $has_next == null then ["couverture_non_mesuree"] else [] end) + (if $coverage.vue_tronquee then ["vue_intake_tronquee"] else [] end)
   + (if ($dups | length) > 0 then ["doublons"] else [] end) + (if ($unknown_in | length) > 0 then ["motifs_inconnus"] else [] end)
   + (if ($hors_export | length) > 0 then ["selection_hors_export"] else [] end) + (if ($tasks_out | length) > 0 then ["taches_hors_univers"] else [] end)
   + (if ($actions_out | length) > 0 then ["actions_hors_univers"] else [] end) + (if ($unaccounted | length) > 0 then ["selection_incomplete"] else [] end)
   + (if ($conflicts | length) > 0 then ["dispositions_contradictoires"] else [] end) + (if ($overlaps | length) > 0 then ["actions_chevauchees"] else [] end)
   + (if $unknown_state > 0 then ["etat_inconnu"] else [] end) + (if $has_selection then [] else ["selection_absente"] end)) as $alerts
| {
    lecture: {tickets: ($tickets | length), uniques: ($unique | length), doublons: ($dups | length), sans_identifiant: $anon},
    par_etat: ($unique | map(.state) | count_by),
    intake: {etats: ["backlog", "unstarted"], dans_perimetre: ($scope | length), avec_wip_optio: ($universe | length),
             assignes: $assigned, non_assignes: $unassigned, bloques: ($blocked | length), par_bloqueur: $by_blocker,
             par_depot: $by_repo, sans_depot: $no_repo, par_label: $by_label},
    exclusions: {fourni: $has_selection, refuses: ($refused_in | length), inconnus: ($unknown_in | length), motifs: $by_motif,
                 motifs_inconnus: $unknown_list, hors_export: $hors_export, taches_hors_univers: $tasks_out, actions_hors_univers: $actions_out,
                 dispositions_contradictoires: $conflicts, chevauchements_actions: $overlaps, non_disposes: $unaccounted, admissibles: $admissibles},
    selection: {retenus: ($tasks | length), revues: ($reviews | length), corrections: ($fixes | length), ids: $action_ids},
    couverture: $coverage, alertes: $alerts
  }
JQ

report="$(jq -c -n --slurpfile L "$linear_file" --slurpfile S "$selection_input" \
  --arg label "$INTAKE_LABEL" --argjson limit "$limit" "$jq_program")"

if [ "$format" = "json" ]; then
  printf '%s\n' "$report"
  exit 0
fi

IFS= read -r -d '' md_program <<'JQ' || true
def pairs: to_entries | map("\(.key)=\(.value)") | join(" ");
["# Entunnelnoir Linear (PLT-718)",
 "- Lus : \(.lecture.uniques) (\(.lecture.doublons) doublons) — par état : \(.par_etat | pairs)",
 "- Intake : \(.intake.dans_perimetre) en backlog/unstarted, \(.intake.avec_wip_optio) avec wip:optio",
 "- Assignés : \(.intake.assignes), non assignés : \(.intake.non_assignes), bloqués : \(.intake.bloques)",
 "- Dépôts : \(.intake.par_depot | pairs) — sans dépôt : \(.intake.sans_depot)",
 "- Labels : \(.intake.par_label | pairs)",
 "- Refusés : \(.exclusions.refuses), inconnus : \(.exclusions.inconnus), Admissibles : \(.exclusions.admissibles)",
 "- Motifs : \(if (.exclusions.motifs | length) == 0 then "aucun" else (.exclusions.motifs | map("\(.motif)=\(.count)") | join(", ")) end)",
 "- Couverture : \(.couverture.motif) (limite \(.couverture.limite_intake), vue \(.couverture.dans_la_vue))",
 "- Alertes : \(if (.alertes | length) == 0 then "aucune" else (.alertes | join(", ")) end)"] | join("\n")
JQ

jq -r "$md_program" <<<"$report"
