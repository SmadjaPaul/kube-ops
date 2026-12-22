#!/usr/bin/env bash
# PLT-522 : sélection déterministe des actions de l'orchestrateur Optio.
#
# Ce script est la version testable des étapes 2 à 5 de
# docs/operations/optio-intake.md. Il ne crée rien : il lit une réponse
# GraphQL Linear, la liste des travaux Optio et un nombre de places, puis écrit
# sur stdout le JSON des actions à prendre. Aucun appel réseau, aucun accès
# cluster, aucune écriture.
#
# Usage :
#   bash scripts/optio/select-actions.sh --linear FILE --work FILE [--slots N]
#                                 [--repos a,b] [--main-repo URL]
#                                 [--hold-label LABEL --hold-reason TEXT] [--all-eligible]
#
# Entrées :
#   --linear FILE  réponse GraphQL Linear, data.issues.nodes : identifier,
#                  title, description, priority, createdAt, url, labels,
#                  assignee, relations bloquantes et état du ticket bloquant.
#                  Une relation de type blockedBy (dans relations) ou de type
#                  blocks (dans inverseRelations) désigne le ticket bloquant.
#   --work FILE    travaux Optio : name, state, repoUrl, prUrl, prNumber,
#                  prChecksStatus, conflicts ; headSha8 (tête actuelle de la PR),
#                  draft (PR en brouillon : jamais relue), retryPending
#                  (reprise attendue) et scopeHold (PR refusée par le seul check
#                  pr-scope-check : ni correction ni revue), facultatifs ;
#                  errorMessage, agentType et hadPr (PR un jour enregistrée, même
#                  retirée de la sélection ; PLT-533 : reprise bornée), facultatifs ;
#                  lastActivityAt et runTarget (tâche figée, PLT-651), facultatifs.
#   --slots N      places d'agent (défaut 8).
#   --hold-label L PLT-607 : un ticket qui porte ce label est écarté avec la raison
#                  --hold-reason AVANT l'attribution des places (il ne prend la place
#                  d'aucun autre ticket). Le dispatcher ne l'emploie plus (PLT-607 :
#                  agent:opus tourne sur l'abonnement Claude).
#   --repos a,b    dépôts configurés dans Optio (défaut : tous les dépôts admis).
#   --main-repo URL  seul dépôt dont les PR donnent des revues et corrections
#                  (défaut : github.com/smadjapaul/kube-ops). Un travail
#                  sans repoUrl est rattaché à ce dépôt.
#   --all-eligible PLT-993 : « create_tasks » porte tous les tickets éligibles, dans l'ordre, sans
#                  limite de places, avec « max_per_pass » : le dispatch applique les places
#                  après les plafonds de quota.
#
# Sortie (stdout, une ligne JSON) :
#   {"create_tasks":[...],
#    "skipped":[{"id","reason"[,"rule","motif"]}]}
#   "rule" et "motif" (PLT-542) n'existent que pour un rejet que le dispatcher
#   signale dans Linear : zone interdite, dépôt absent, ambigu ou non admis. Le
#   motif est le terme de la liste des règles ou le nom de dépôt, jamais un
#   extrait du ticket.
#
# Règles reprises de la consigne de l'orchestrateur, sans en ajouter :
#   - un ticket écarté porte sa raison dans skipped (première règle satisfaite,
#     dans l'ordre de la consigne) ;
#   - la ligne « Dépôt: <nom> » est cherchée ligne par ligne, avec un nom de la
#     liste ALLOWED_REPOS (une ponctuation finale est ignorée) : une mention dans une autre phrase ne vaut pas la
#     ligne, et deux dépôts différents écartent le ticket ;
#   - un ticket éligible mais sans place libre n'est ni créé ni écarté : il sera
#     repris au passage suivant ;
#   - PLT-915 : aucune revue ni correction n'est créée (factory-review relit, factory-merge
#     merge, Optio reprend nativement) : les places libres vont toutes aux tâches (étape 5) ;
#   - PLT-533, reprise bornée : un ticket dont toutes les tâches « [ID]… » sont
#     finies sans PR (needs_attention, ou failed d'un agent Pi, que le dispatch ne
#     reprend pas lui-même), sans reprise en attente, reçoit une nouvelle tâche
#     « [ID] titre (tentative N) ». Deux tentatives au plus hors échecs de quota
#     (usage limit, 429), six au total ; au-delà le ticket est écarté ;
#   - PLT-642, tranche suivante : « nextTranche » (URL des PR mergées et partielles, posé
#     par le dispatch) rouvre un ticket dont toutes les tâches sont terminales, sous les mêmes
#     plafonds (les tâches sans PR comptent) : « [ID] titre (tranche N) ».
#
# États de travail terminaux : completed (terminé), cancelled (annulé, graphie de
# l'API Optio ; « canceled » toléré), failed (échoué). Ne prennent pas non plus de
# place, faute d'agent en cours : pr_opened, needs_attention, waiting_on_deps.
# Tout autre état (pending, queued, provisioning, running, état inconnu) occupe
# une place.
#
# PLT-651 : une tâche « running » du cluster sans activité (lastActivityAt) depuis
# STALE_IDLE_HOURS est figée. Au plus MAX_STALE_RELEASED tâches figées rendent leur place
# (même règle dans scripts/optio/dispatch.sh). pending, queued, provisioning, état inconnu,
# date absente, illisible ou future : la tâche garde sa place.
#
# PLT-1058, ordre des tickets : Urgent, rang du chantier (chantiers.json, label Linear
# « Chantier › <id> »), priorité, tickets débloqués, ancienneté. Sans chantier connu : dernier
# rang, trié comme avant (priorité, palier, débloqués, ancienneté). Le fichier est lu à côté du
# sélecteur, ou par OPTIO_CHANTIERS. Illisible ou invalide : ordre d'avant pour tous les tickets,
# message sur stderr et champ « chantiers_error » dans la sortie. Un label du groupe absent de la
# liste est nommé dans « chantiers_unknown ». Même ordre dans triage.py (order_key).
#
# Codes de retour : 0 succès, 2 usage ou entrée invalide.
set -euo pipefail

# Seule exclusion par le texte (décision de Paul du 30/11) : un ticket qui demande un apply
# OpenTofu ou Terraform sur le serveur (Proxmox ou Talos). Chaque motif est une expression
# régulière insensible à la casse, cherchée dans le titre et la description ; tous doivent
# correspondre. PLT-639 : avant la recherche, on retire les adresses linear.app et github.com (leur slug cite
# « apply ») et les jetons d'épinglage `outil@version` des seuls outils connus (`terraform@1.17.3`, jamais `talos@`), faux positifs de PLT-442.
# Pas de « (?=…) » : sur un long texte, jq échoue (retry-limit-in-match) et
# tout le passage tombe.
readonly FORBIDDEN_ZONES='[{"term": "apply Proxmox ou Talos",
  "patterns": ["proxmox|talos", "apply|applie|appliqu|terraform|opentofu|\\btofu\\b"]}]'

# Dépôts qu'un ticket peut désigner par sa ligne « Dépôt: <nom> ».
# PLT-533 : tentatives d'un ticket dont les tâches finissent sans PR.
readonly MAX_TICKET_ATTEMPTS=2
readonly MAX_TICKET_TASKS=6
readonly MAX_PER_PASS=5
# PLT-750 : la reconnaissance d'un quota épuisé est partagée (scripts/optio/quota.jq).
# Le dispatch transmet le verdict qu'il a calculé à la lecture (quotaFailure) ; le
# sélecteur seul le recalcule avec le même module.
readonly QUOTA_MODULE_NAME="quota.jq"
readonly CHANTIERS_NAME="chantiers.json"

readonly ALLOWED_REPOS=(
  kube-ops
  agent-harness
  website
  homelab-infra
  Atlas
  ha-config
  terraform-provider-polyfin
  terraform-provider-aiostreams
  content-factory
)

# PLT-651 : seuil d'inactivité et nombre maximal de places rendues par des tâches figées.
readonly STALE_IDLE_HOURS=3
readonly MAX_STALE_RELEASED=2

usage() {
  echo "usage: optio/select-actions.sh --linear FILE --work FILE [--slots N] [--repos a,b] [--main-repo URL]" >&2
}

die() {
  echo "optio-select-actions: $*" >&2
  exit 2
}

linear_file=""
work_file=""
slots=8
repos_csv=""
repos_given=false
main_repo="github.com/smadjapaul/kube-ops"
hold_label=""
hold_reason=""
all_eligible=false

while [ "$#" -gt 0 ]; do
  case "$1" in
    --linear)
      [ "$#" -ge 2 ] || die "--linear needs a file"
      linear_file=$2
      shift 2
      ;;
    --work)
      [ "$#" -ge 2 ] || die "--work needs a file"
      work_file=$2
      shift 2
      ;;
    --slots)
      [ "$#" -ge 2 ] || die "--slots needs a number"
      slots=$2
      shift 2
      ;;
    --repos)
      [ "$#" -ge 2 ] || die "--repos needs a list"
      repos_csv=$2
      repos_given=true
      shift 2
      ;;
    --hold-label)
      [ "$#" -ge 2 ] || die "--hold-label needs a label"
      hold_label=$2
      shift 2
      ;;
    --hold-reason)
      [ "$#" -ge 2 ] || die "--hold-reason needs a text"
      hold_reason=$2
      shift 2
      ;;
    --all-eligible)
      all_eligible=true
      shift
      ;;
    --main-repo)
      [ "$#" -ge 2 ] || die "--main-repo needs an url"
      main_repo=$2
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[ -n "$linear_file" ] || { usage; die "--linear is required"; }
[ -n "$work_file" ] || { usage; die "--work is required"; }
case "$slots" in
  '' | *[!0-9]*) die "--slots must be a non-negative integer" ;;
esac

[ -r "$linear_file" ] || die "cannot read --linear file: $linear_file"
[ -r "$work_file" ] || die "cannot read --work file: $work_file"
jq . "$linear_file" >/dev/null 2>&1 || die "invalid JSON in --linear file: $linear_file"
jq . "$work_file" >/dev/null 2>&1 || die "invalid JSON in --work file: $work_file"

# PLT-750 : le module jq partagé. Il est lu à côté du sélecteur : le dispatch lui
# indique le sien, un sélecteur téléchargé seul trouve le sien à côté de lui.
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
quota_module="${OPTIO_QUOTA_MODULE:-$script_dir/$QUOTA_MODULE_NAME}"
[ -r "$quota_module" ] || die "the shared quota module is missing: $quota_module"
quota_lib="$(cat "$quota_module")"

# PLT-1058 : {"ranks": {id: rang}} ou {"error": cause}. Une liste invalide n'arrête jamais la sélection.
chantiers_file="${OPTIO_CHANTIERS:-$script_dir/$CHANTIERS_NAME}"
chantiers_json="$(jq -c -s '
  def bad($m): {ranks: {}, error: $m};
  if length != 1 or (.[0] | type) != "object" or (.[0].chantiers | type) != "array" or (.[0].chantiers | length) == 0
  then bad("liste « chantiers » absente ou vide")
  else .[0].chantiers as $c
    | if ($c | all(type == "object" and (.id | type) == "string" and (.id | test("^[a-z0-9]+(-[a-z0-9]+)*$"))
                   and (.rang | type) == "number" and .rang >= 1 and .rang == (.rang | floor)) | not)
      then bad("entrée sans id ou rang valide")
      elif ($c | map(.id) | unique | length) != ($c | length) then bad("id en double")
      elif ($c | map(.rang) | unique | length) != ($c | length) then bad("rang en double")
      else {ranks: ($c | map({key: .id, value: .rang}) | from_entries), error: null} end
  end' "$chantiers_file" 2>/dev/null)" || chantiers_json=""
[ -n "$chantiers_json" ] || chantiers_json='{"ranks":{},"error":"fichier absent ou illisible"}'
chantiers_error="$(jq -r '.error // empty' <<<"$chantiers_json")"
[ -z "$chantiers_error" ] ||
  echo "optio-select-actions: chantiers ignorés, ordre par priorité et palier : $chantiers_error" >&2

forbidden_json=$FORBIDDEN_ZONES

allowed_json="$(printf '%s\n' "${ALLOWED_REPOS[@]}" | jq -Rn '[inputs]')"
if [ "$repos_given" = false ]; then
  repos_csv="$(IFS=,; printf '%s' "${ALLOWED_REPOS[*]}")"
fi
configured_json="$(jq -cn --arg csv "$repos_csv" '$csv | split(",") | map(select(length > 0) | ascii_downcase)')"

IFS= read -r -d '' jq_program <<'JQ' || true
# --- helpers ---------------------------------------------------------------

def lc:
  ascii_downcase;

def as_int:
  if type == "number" then .
  elif type == "string" and test("^-?[0-9]+$") then tonumber
  else null end;

def truthy:
  if . == null then false
  elif type == "boolean" then .
  elif type == "number" then . != 0
  elif type == "string" then ((length > 0) and (lc != "false") and (lc != "0") and (lc != "no"))
  elif type == "array" or type == "object" then length > 0
  else false end;

def norm_labels:
  if . == null then []
  elif type == "string" then [.]
  elif type == "array" then
    [.[] | if type == "string" then . else ((.name // "") | tostring) end | select(length > 0)]
  elif type == "object" and ((.nodes // null) | type) == "array" then
    (.nodes | norm_labels)
  else [] end;

def norm_state:
  if . == null then ""
  elif type == "string" then lc
  elif type == "object" then
    ((.type // .name // "") | if type == "string" then lc else "" end)
  else "" end;

def rel_type:
  (lc | gsub("[^a-z]"; ""));

def terminal_state:
  (. == "completed" or . == "cancelled" or . == "canceled" or . == "failed");

def active_state:
  (terminal_state | not);

# Un travail qui consomme, ou va consommer, un agent.
def agent_state:
  (active_state
   and . != "pr_opened" and . != "needs_attention" and . != "waiting_on_deps");

# PLT-651 : figée = « running » du cluster sans activité mesurée depuis le seuil.
def epoch: (try (sub("\\.[0-9]+"; "") | fromdateiso8601) catch null);

def stale:
  (.lastActivityAt | epoch) as $s
  | (.state == "running" and .runTarget != "local"
     and $s != null and (now - $s) > $idle_seconds);

def norm_url:
  (lc | sub("^https?://"; "") | sub("/+$"; "") | sub("\\.git$"; "") | sub("/+$"; ""));

def repo_names:
  [split("\n")[]
   # Une ponctuation finale (« Dépôt: kube-ops. ») ne fait pas partie du nom (PLT-533).
   | [match("^\\s*dépôt\\s*:\\s*([A-Za-z0-9._-]*[A-Za-z0-9_-])[ \\t]*[.,;:!]*\\s*$"; "i")]
   | .[0] // empty
   | (.captures[0].string | lc) as $n
   | $allowed[]
   | select(lc == $n)]
  | unique;

def finished_state:
  (. == "completed" or . == "cancelled" or . == "canceled" or . == "done");

def prio_rank:
  if . == 1 then 1
  elif . == 2 then 2
  elif . == 3 then 3
  elif . == 4 then 4
  elif . == 0 then 5
  else 6 end;

def has_assignee:
  if (.assignee? | type) == "object" then
    (((.assignee.name // .assignee.id // .assignee.email // "") | tostring) | length) > 0
  elif (.assignee? | type) == "string" then
    ((.assignee | length) > 0)
  else false end;

# Capture nommée "n" d'une expression régulière. Les versions de jq
# n'exposent pas les captures nommées de la même façon (.n, .namedCaptures.n
# ou la capture nommée dans .captures) : les trois formes sont lues.
def captured_n:
  (.n // .namedCaptures.n // ([.captures[]? | select(.name == "n") | .string][0]) // empty);

# Numéro de PR : le champ prNumber s'il est là, sinon le numéro déduit de
# l'URL. capture() est gardé dans un try : jq 1.6 lève une erreur quand l'URL
# ne correspond pas, jq 1.7 renvoie un résultat vide. Sans ce garde-fou, le
# script s'arrête sur le premier travail sans PR.
def pr_number:
  (if (.prNumber? | type) == "number" then .prNumber
   elif ((.prNumber? // "") | type) == "string" then ((.prNumber | as_int) // null)
   else null end) as $n
  | if $n != null then $n
    else ([((.prUrl // "")
             | (try capture("/(?:pull|merge_requests)/(?<n>[0-9]+)") catch empty)
             | captured_n
             | tonumber?)] | .[0])
    end;

def blockers_of:
  ((.blockers? // []) | if type == "array" then . else [] end) as $explicit
  | (((.relations? // {}) | (.nodes? // [])) | if type == "array" then . else [] end) as $rel
  | (((.inverseRelations? // {}) | (.nodes? // [])) | if type == "array" then . else [] end) as $inv
  | ($explicit
     + [$rel[] | select(((.type // "") | rel_type) == "blockedby") | (.relatedIssue // empty)]
     # Une relation entrante porte le bloqueur dans « issue » : « relatedIssue » y
     # désigne le ticket lui-même (PLT-562).
     + [$inv[] | select(((.type // "") | rel_type) as $t | ($t == "blocks" or $t == "blockedby"))
             | (.issue // .relatedIssue // empty)])
  | map(select(type == "object"))
  | map({identifier: ((.identifier // .id // "") | tostring), state: (.state | norm_state)});

# PLT-562 : palier (P0, J1 à J7) puis nombre de tickets ouverts débloqués,
# comme Atlas priorities.yaml.
def palier_rank:
  ([.[] | if . == "P0" then 0 elif test("^J[1-7]$") then (.[1:] | tonumber) else empty end] | min) // 8;

# PLT-1058 : noms du groupe Linear « Chantier ». L'API rend le nom court et le groupe dans parent :
# sans le parent, « Domaine › donnees » passerait pour un chantier.
def chantier_names:
  (if type == "object" then (.nodes? // []) else . end)
  | [(if type == "array" then .[] else empty end)
     | (if type == "object" then . else {name: .} end)
     | ((.name // "") | tostring) as $name
     | (((.parent? // {}) | .name? // "") | tostring | lc) as $group
     | if $group == "chantier" then $name
       elif ($name | lc | startswith("chantier › ")) then ($name | .[("chantier › " | length):])
       else empty end
     | lc];

# Clé de tri d'un ticket normalisé. Le palier ne compte que sans chantier connu.
def order_key:
  ([.chantiers[] | $chantiers.ranks[.] // empty] | min) as $rank
  | [(if .priority == 1 then 0 else 1 end),
     (if $rank == null then 1 else 0 end), ($rank // 0),
     (.priority | prio_rank),
     (if $rank == null then (.labels | palier_rank) else 0 end),
     (- .unblocks), .createdAt, .identifier];

def unblocks_count:
  [(((.relations? // {}) | (.nodes? // [])) | if type == "array" then . else [] end)[]
   | select(((.type // "") | rel_type) == "blocks")
   | (.relatedIssue // empty)
   | select((.state | norm_state | finished_state) | not)]
  | length;

def norm_issue:
  {
    identifier: ((.identifier // "") | tostring),
    title: ((.title // "") | tostring),
    description: ((.description // "") | tostring),
    priority: ((.priority | as_int) // 0),
    createdAt: ((.createdAt // "") | tostring),
    url: ((.url // "") | tostring),
    labels: (.labels | norm_labels),
    chantiers: (.labels | chantier_names),
    assigned: has_assignee,
    nextTranche: (.nextTranche // []),
    blockers: blockers_of,
    unblocks: unblocks_count
  };

def norm_work:
  (((.repoUrl // "") | tostring) | norm_url) as $repo
  | ($main_repo | norm_url) as $main
  | (((.prUrl // "") | tostring) | norm_url) as $url
  | {
    main: (($repo == "" or $repo == $main)
           and ($url == "" or ($url | startswith("github.com/") | not)
                or ($url | startswith($main + "/")))),
    headSha8: ((.headSha8 // "") | tostring),
    retryPending: ((.retryPending // false) | truthy),
    name: ((.name // "") | tostring),
    state: (.state | norm_state),
    prNumber: pr_number,
    prUrl: ((.prUrl // "") | tostring),
    checks: ((.prChecksStatus // "") | lc),
    conflicts: ((.conflicts // false) | truthy),
    draft: ((.draft // false) | truthy),
    scopeHold: ((.scopeHold // false) | truthy),
    errorMessage: ((.errorMessage // "") | tostring),
    # PLT-750 : le verdict transmis par le dispatch (absent : recalculé ici).
    quotaFailure: (if has("quotaFailure") and (.quotaFailure != null)
                  then (.quotaFailure | truthy) else null end),
    hadPr: ((.hadPr // false) | truthy),
    agentType: ((.agentType // "") | tostring | lc),
    lastActivityAt: ((.lastActivityAt // "") | tostring),
    runTarget: ((.runTarget // "") | tostring | lc)
  }
  | . + {stale: (stale)};

# PLT-533 : tâche de ticket finie sans PR, que le dispatch ne reprend pas lui-même.
# Une tâche Claude en échec garde la reprise du dispatch (retryPending, puis le plafond).
def dead_ticket_task:
  (.prNumber == null) and (.prUrl == "") and (.hadPr | not) and (.retryPending | not)
  and (.state == "needs_attention" or (.state == "failed" and .agentType == "pi"));

# PLT-603, assoupli : un budget de requêtes épuisé repart une fois à neuf ; au second, ticket à découper.
def turns_hit: ((.errorMessage // "") | tostring | test("error_max_turns"));

# PLT-750 : le verdict de quota. Le dispatch le transmet (quotaFailure) ; sinon il est
# recalculé ici, sur le message d'origine, avec le module partagé.
def quota_failure:
  (if .quotaFailure != null then .quotaFailure
   else (((.errorMessage // "") | tostring) | quota_recognized) end);

# --- entrées ---------------------------------------------------------------

($linear[0] // {}) as $L
| ($work[0] // {}) as $W
| (if ($L | type) == "object" then
     (if ($L.data | type) == "object" then ($L.data.issues // null)
      elif ($L.issues | type) == "object" then $L.issues
      elif ($L.issues | type) == "array" then {nodes: $L.issues}
      else null end)
   else null end) as $raw_issues
| (if ($raw_issues | type) == "object" then ($raw_issues.nodes // [])
   elif ($raw_issues | type) == "array" then $raw_issues
   else [] end) as $issue_nodes
| (if ($W | type) == "array" then $W
   elif ($W | type) == "object" then ($W.works // [])
   else [] end) as $work_nodes
| ([$work_nodes[] | norm_work]) as $works
| ([$issue_nodes[] | norm_issue]) as $issues

# --- étapes 2 et 3 : écarts ------------------------------------------------

| [$issues[]
   | . as $i
   | (($i.title + "\n" + $i.description)
      | gsub("https?://(linear\\.app|github\\.com)/[^ )\"\n>]+"; " ")
      | gsub("\\b(terraform|opentofu|tofu|node|python|talosctl|kubectl|helm|kustomize|gitleaks|semgrep|osv-scanner)@[0-9][A-Za-z0-9._+-]*"; " ")) as $text
   | ([$forbidden[] | select(all(.patterns[]; . as $p | $text | test($p; "i"))) | .term]) as $zones
   | ([$works[] | select((.name | startswith("[" + $i.identifier + "]")))]) as $own
   | ($own | map(select(.name | startswith("[" + $i.identifier + "] vérification RUNTIME")) | not)) as $code
   | ((($own | length) > 0) and ($code | all) and ($own | all(dead_ticket_task))) as $reprise
   | ([$own[] | select(quota_failure | not)] | length) as $attempts
   | ([$own[] | .name]) as $dupes
   # PLT-642 : le dispatch a prouvé les PR ; ici, les tâches. Toute tâche active bloque.
   # hadPr est volontairement redondant : une PR jointe à la main ne suffit pas sans PR de tâche.
   | (($i.nextTranche | length) > 0
      and ($own | any(.hadPr or .prUrl != "" or .prNumber != null))
      and ($own | all((.state | terminal_state) and (.retryPending | not)))) as $next
   | ([$own[] | select((.name | startswith("[" + $i.identifier + "] vérification RUNTIME")) | not)
       | select((.hadPr or .prUrl != "" or .prNumber != null or quota_failure) | not)] | length) as $no_pr
   | ([$i.blockers[] | select((.state | finished_state) | not) | .identifier] | sort) as $open
   | ($i.labels | map(lc)) as $labels_lc
   | ($i.labels | map(select((lc | startswith("attend:"))))) as $attend
   | ($labels_lc | index("needs-operator")) as $needs_operator
   | ($labels_lc | index("différé")) as $deferred
   | ($i.description | repo_names) as $repos
   | ($repos[0] // "") as $repo
   | $zones as $blocking
   | (if $i.assigned then {reason: "assigné"}
      elif ($open | length) > 0 then
        {reason: ("bloqué par un ticket non terminé : " + ($open | join(", ")))}
      elif $needs_operator != null then {reason: "label interdit : Needs-operator"}
      elif $deferred != null then {reason: "label interdit : Différé"}
      elif ($attend | length) > 0 then {reason: ("label interdit : " + $attend[0])}
      elif ($repos | length) == 0 then
        {reason: "description sans ligne Dépôt reconnue", rule: "dépôt absent", motif: ""}
      elif ($repos | length) > 1 then
        {reason: ("plusieurs dépôts désignés : " + ($repos | join(", "))),
         rule: "dépôt ambigu", motif: ($repos | join(", "))}
      elif ($repo | lc) as $r | ($configured | index($r)) == null then
        {reason: ("dépôt non configuré dans Optio : " + $repo),
         rule: "dépôt non admis", motif: $repo}
      elif ($blocking | length) > 0 then
        {reason: ("zone interdite citée : " + $blocking[0]),
         rule: "zone interdite", motif: $blocking[0]}
      elif $hold_label != "" and ($labels_lc | index($hold_label | lc)) != null then
        {reason: (if $hold_reason != "" then $hold_reason else "label en attente : " + $hold_label end)}
      elif $reprise and ($attempts >= $max_attempts or ($own | length) >= $max_tasks) then
        {reason: ("tentatives épuisées : " + ($own | length | tostring) + " tâches finies sans PR")}
      elif $reprise and ([$own[] | select(turns_hit)] | length) >= 2 then
        {reason: "budget de requêtes épuisé deux fois (error_max_turns) : ticket à découper"}
      elif $reprise then null
      elif $next and $no_pr >= $max_attempts then {reason: "plafond de tâches sans PR atteint"}
      elif $next and ($own | length) >= $max_tasks then {reason: "plafond total de tâches atteint"}
      elif $next then null
      elif ($dupes | length) > 0 then {reason: ("travail existant : " + $dupes[0])}
      else null end) as $skip
   | . + {repo: $repo, skip_reason: ($skip.reason // null), skip_rule: ($skip.rule // null),
          skip_motif: ($skip.motif // null),
          attempt: (if $reprise then ($own | length) + 1 else 1 end),
          tranche: (if $next and $skip == null then ($own | length) + 1 else null end)}
  ] as $decided

# --- étape 4 : places --------------------------------------------------------

# PLT-651 : les tâches figées rendent au plus $max_released places.
| ([$works[] | select((.state | agent_state))]
   | length - ([([.[] | select(.stale)] | length), $max_released] | min)) as $busy_count
| ($slots - $busy_count) as $free_raw
| (if $free_raw < 0 then 0 else $free_raw end) as $free_slots

# --- étape 5 : tickets sur les places restantes ------------------------------

| $free_slots as $remaining
| ([$decided[] | select(.skip_reason == null)]) as $eligible
| ($eligible | sort_by(order_key)) as $ordered
| (if $chantiers.error != null then []
   else [$eligible[] | .identifier as $id | .chantiers[] | select($chantiers.ranks[.] == null) | $id + " : " + .] | sort
   end) as $unknown
| (if $all_eligible then $ordered else $ordered[0:$max_per_pass][0:$remaining] end) as $tasks

# --- sortie stable ---------------------------------------------------------

| {
    create_tasks: ([$tasks[]
                    | {identifier: .identifier,
                       name: ("[" + .identifier + "] " + .title
                              + (if .tranche != null then " (tranche " + (.tranche | tostring) + ")"
                                 elif .attempt > 1 then " (tentative " + (.attempt | tostring) + ")" else "" end)),
                       title: .title,
                       repo: .repo,
                       url: .url,
                       priority: .priority,
                       createdAt: .createdAt,
                       description: (.description
                         + (if .tranche != null then "\n\nTranche suivante : déjà mergé dans " + (.nextTranche | join(", "))
                              + ". Livre seulement ce qui reste (ligne « Reste : » de ces PR)." else "" end))}]),
    skipped: ([$decided[]
               | select(.skip_reason != null)
               | {id: .identifier, reason: .skip_reason}
                 + (if .skip_rule != null then {rule: .skip_rule, motif: .skip_motif} else {} end)]
              | sort_by(.id))
  }
  + (if $all_eligible then {max_per_pass: $max_per_pass} else {} end)
  + (if $chantiers.error != null then {chantiers_error: $chantiers.error} else {} end)
  + (if ($unknown | length) > 0 then {chantiers_unknown: $unknown} else {} end)
JQ

decision="$(jq -c -n \
  --slurpfile linear "$linear_file" \
  --slurpfile work "$work_file" \
  --argjson slots "$slots" \
  --argjson idle_seconds "$((STALE_IDLE_HOURS * 3600))" \
  --argjson max_released "$MAX_STALE_RELEASED" \
  --argjson forbidden "$forbidden_json" \
  --argjson allowed "$allowed_json" \
  --argjson configured "$configured_json" \
  --arg main_repo "$main_repo" \
  --argjson max_attempts "$MAX_TICKET_ATTEMPTS" \
  --argjson max_tasks "$MAX_TICKET_TASKS" \
  --argjson max_per_pass "$MAX_PER_PASS" \
  --argjson chantiers "$chantiers_json" \
  --argjson all_eligible "$all_eligible" \
  --arg hold_label "$hold_label" \
  --arg hold_reason "$hold_reason" \
  "$quota_lib
$jq_program")"
[ -n "$decision" ] || die "internal error: empty decision"
printf '%s\n' "$decision"
