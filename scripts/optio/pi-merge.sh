#!/usr/bin/env bash
# PLT-676 : merge déterministe d'une PR de la factory, sans modèle (mandat Pi du 30/11, point 1).
#
# Le relecteur émet un verdict ; ce script décide seul du merge, sans jeton de modèle. Il ne
# juge que des fichiers fournis par l'appelant (aucune lecture réseau) et refuse au moindre
# doute. Sans --apply, il n'écrit rien : il affiche la décision et la commande prévue.
#
# Conditions, toutes requises (une raison par condition manquante) :
#   1. dépôt : connu de pi-release.json, propriétaire attendu, factory_merge == "policy" ;
#   2. PR : ouverte, prête, non mergée, base attendue, branche optio/… du dépôt lui-même,
#      auteur parmi les identités de worker, tête égale à --head-sha si donné ;
#   3. conflits : mergeable == true et mergeable_state == "clean" (« unknown » : refus) ;
#   4. checks : chaque check requis par les règles de la base, au succès sur la tête, émis par
#      l'App attendue ; aucun check de la tête en cours ou en échec ; liste complète ;
#   5. périmètre : pr-scope-check.sh au vert ; chemin réservé = merge réservé à Paul, jamais
#      fait par ce script, même approuvé ;
#   6. verdict indépendant : la dernière revue décisive d'un relecteur autorisé est APPROVED
#      sur la tête exacte et porte une seule ligne FACTORY_REVIEW_VERDICT={...} au schéma
#      factory.review-verdict/v1 d'agent-harness (approve, 0 bloquant, sans escalade, rôle
#      pr-reviewer, même dépôt, même PR, même tête, enveloppe citée) ; aucun refus en cours.
#      La revue est publiée par le publicateur du dispatcher après contrôle de l'enveloppe
#      signée : ce script fait confiance à l'identité du relecteur, pas au texte.
#      Un commentaire (revue COMMENTED, commentaire de PR) ne compte jamais. Un relecteur
#      autorisé ne peut pas être une identité de worker (politique refusée sinon) : un verdict
#      écrit par le worker ne vaut rien, et s'il en écrit un, la raison est marquée sécurité.
#
# Merge (--apply) : refusé tant que la politique porte "apply": false (isolation des revues non
# prouvée : pod Optio partagé). Ensuite : PUT pulls/N/merge avec sha=<tête jugée> (équivalent de --match-head-commit :
# GitHub refuse si la tête a bougé). Jamais --admin, jamais de contournement des règles.
#
# Usage :
#   bash scripts/optio/pi-merge.sh --repo OWNER/NAME --release FILE --pull FILE --files FILE
#        --reviews FILE --checks FILE --rules FILE --tree FILE --review-task-id ID --base-sha SHA
#        [--policy FILE] [--head-sha SHA] [--apply]
#   --review-task-id  tâche de revue créée et enregistrée par le dispatcher pour cette tête
#   --base-sha        merge-base de la PR (API compare), égal au base_sha du verdict
#   --release  scripts/optio/pi-release.json (politique de merge par dépôt)
#   --policy   identités et réglages (défaut : scripts/optio/pi-merge-policy.json)
#   --pull     API REST « pulls/N »
#   --files    API REST « pulls/N/files » (toutes les pages)
#   --reviews  API REST « pulls/N/reviews » (toutes les pages)
#   --checks   API REST « commits/<tête>/check-runs » (objet avec total_count, toutes les pages)
#   --rules    API REST « rules/branches/<base> »
#   --tree     API REST « git/trees/<tête>?recursive=1 » (non tronqué) : mode de chaque fichier
#
# Sortie : une ligne JSON {"decision":"merge"|"refuse","repo","pr","head","security",
#   "reasons":[{"code","detail"}],"command":[...]} sur stdout.
# Codes de retour : 0 mergeable (essai) ou mergée (--apply), 1 refusée,
#   2 usage ou entrée illisible (refus), 4 merge demandé et refusé par GitHub.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Format du verdict : agent-harness docs/optio-pi-roles.md (#137), seul schéma accepté.
readonly VERDICT_SCHEMA='factory.review-verdict/v1'
readonly VERDICT_MARKER='FACTORY_REVIEW_VERDICT='
readonly RESERVED_LINE='^FAIL: (chemin|fichier) réservé '

repo="" release="" policy="$script_dir/pi-merge-policy.json" pull="" files="" reviews=""
checks="" rules="" want_head="" apply=false review_task="" base_sha="" env_sha="" env_nonce="" tree=""

# Entrée illisible : refus, jamais merge.
die() {
  jq -cn --arg d "$*" '{decision: "refuse", security: false,
    reasons: [{code: "invalid_input", detail: $d}]}' 2>/dev/null ||
    echo '{"decision":"refuse","reasons":[{"code":"invalid_input"}]}'
  echo "optio-pi-merge: $*" >&2
  exit 2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo|--release|--policy|--pull|--files|--reviews|--checks|--rules|--head-sha|--review-task-id|--base-sha|--envelope-sha256|--envelope-nonce|--tree)
      [ "$#" -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --repo) repo=$2 ;; --release) release=$2 ;; --policy) policy=$2 ;;
        --pull) pull=$2 ;; --files) files=$2 ;; --reviews) reviews=$2 ;;
        --checks) checks=$2 ;; --rules) rules=$2 ;; --head-sha) want_head=$2 ;;
        --review-task-id) review_task=$2 ;; --base-sha) base_sha=$2 ;;
        --envelope-sha256) env_sha=$2 ;; --envelope-nonce) env_nonce=$2 ;; --tree) tree=$2 ;;
      esac
      shift 2 ;;
    --apply) apply=true; shift ;;
    *) die "unknown argument $1" ;;
  esac
done
command -v jq >/dev/null || die "jq is required"
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "--repo OWNER/NAME required"
# Tâche de revue enregistrée par le dispatcher pour cette tête, et base de la revue (merge-base).
[[ "$review_task" =~ ^[A-Za-z0-9-]{1,64}$ ]] || die "--review-task-id required (task recorded by the dispatcher)"
[[ "$base_sha" =~ ^[0-9a-f]{40}$ ]] || die "--base-sha required (merge-base of the PR, full SHA)"
# Enveloppe enregistrée par le dispatcher pour cette tâche de revue (registre nonce -> tâche).
[[ "$env_sha" =~ ^[0-9a-f]{64}$ ]] || die "--envelope-sha256 required (envelope recorded by the dispatcher)"
[[ "$env_nonce" =~ ^[0-9a-f]{32}$ ]] || die "--envelope-nonce required (nonce recorded by the dispatcher)"
for f in "$release" "$policy" "$pull" "$files" "$reviews" "$checks" "$rules" "$tree"; do
  [ -n "$f" ] && [ -r "$f" ] || die "missing or unreadable input file: ${f:-<none>}"
done
for f in "$release" "$policy" "$pull" "$files" "$reviews" "$checks" "$rules" "$tree"; do
  # Exactement un document : des pages concaténées ou un fichier vide sont refusés.
  jq -se 'length == 1' "$f" >/dev/null 2>&1 || die "invalid JSON (one document expected): $f"
done

# Politique d'identités : relecteurs et workers disjoints, sinon l'indépendance est impossible.
jq -e '
  def logins: type == "array" and all(.[]; type == "string" and length > 0);
  .schema == 1 and (.owner | type == "string" and length > 0)
  and (.base | type == "string" and length > 0)
  and (.branch_prefix | type == "string" and length > 0)
  and (.merge_method | IN("merge", "squash", "rebase"))
  and (.workers | logins and length > 0) and (.reviewers | logins) and (.scope_repos | logins)
  and (.apply | type == "boolean")
  and ([.reviewers[] | ascii_downcase] - [.workers[] | ascii_downcase] | length) == (.reviewers | length)
' "$policy" >/dev/null || die "invalid merge policy (reviewers must be disjoint from workers): $policy"

jq -e '(type == "object") and (.number | type == "number") and (.head.sha | type == "string")' "$pull" >/dev/null ||
  die "pull: number and head.sha required"
jq -e 'type == "array" and all(.[]; (.filename | type == "string")
       and (.additions | type == "number" and . >= 0 and . == floor and . < 1e9)
       and (.deletions | type == "number" and . >= 0 and . == floor and . < 1e9))' "$files" >/dev/null ||
  die "files: array of files with integer additions and deletions expected"
# Toutes les pages : la liste doit compter autant de fichiers que la PR.
jq -e --slurpfile f "$files" '(.changed_files | type == "number") and .changed_files == ($f[0] | length)' \
  "$pull" >/dev/null || die "files: list incomplete (changed_files differs)"
jq -e 'type == "array" and all(.[]; (.user.login | type == "string") and (.state | type == "string"))' "$reviews" >/dev/null ||
  die "reviews: array of reviews expected"
jq -e '(.check_runs | type == "array") and (.total_count == (.check_runs | length))' "$checks" >/dev/null ||
  die "checks: incomplete or invalid check-runs list (total_count differs)"
jq -e 'type == "array"' "$rules" >/dev/null || die "rules: array expected"

number=$(jq -r '.number' "$pull")
head=$(jq -r '.head.sha' "$pull")
[[ "$head" =~ ^[0-9a-f]{40}$ ]] || die "pull: head.sha is not a full SHA"
repo_owner=${repo%%/*}
repo_name=${repo#*/}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
: >"$work/reasons.ndjson"
security=false
refuse() { # refuse <code> <détail>
  jq -cn --arg c "$1" --arg d "$2" '{code: $c, detail: $d}' >>"$work/reasons.ndjson"
}

# 1. Politique du dépôt.
repo_policy=$(jq -r --arg o "$repo_owner" --arg n "$repo_name" '
  if (.owner | ascii_downcase) != ($o | ascii_downcase) then "unknown_owner"
  else ([.repos[]? | select((.name | ascii_downcase) == ($n | ascii_downcase)) | .factory_merge]
        | if length == 1 then .[0] else "unknown_repo" end) end' "$release") ||
  die "release: unreadable"
case "$repo_policy" in
  policy) ;;
  pr-only) refuse pr_only "dépôt pr-only dans pi-release.json : le merge reste humain" ;;
  *) refuse unknown_repo "dépôt absent de pi-release.json ou propriétaire inattendu ($repo_policy)" ;;
esac

# La liste des chemins réservés de pr-scope-check.sh est celle de kube-ops : ailleurs, refus.
if ! jq -e --arg n "$repo_name" '[.scope_repos[] | ascii_downcase] | index($n | ascii_downcase) != null' \
  "$policy" >/dev/null; then
  refuse scope_unknown "chemins réservés de $repo_name non décrits par pr-scope-check.sh"
fi

# 2. État de la PR et identité de l'auteur.
jq -r --slurpfile p "$policy" --arg repo "$repo" --arg want "$want_head" '
  $p[0] as $pol
  | def r($c; $d): "\($c)\t\($d)";
  (if .state != "open" then r("not_open"; "état \(.state)") else empty end),
  (if .merged == true or .merged_at != null then r("already_merged"; "PR déjà mergée") else empty end),
  (if .draft != false then r("draft"; "PR en brouillon ou état brouillon illisible") else empty end),
  (if .base.ref != $pol.base then r("wrong_base"; "base \(.base.ref), attendu \($pol.base)") else empty end),
  (if ((.base.repo.full_name // "") | ascii_downcase) != ($repo | ascii_downcase)
   then r("wrong_repo"; "PR d un autre dépôt") else empty end),
  (if ((.head.repo.full_name // "") | ascii_downcase) != ($repo | ascii_downcase)
   then r("fork"; "branche hors du dépôt (fork ou dépôt supprimé)") else empty end),
  (if ((.head.ref // "") | startswith($pol.branch_prefix)) | not
   then r("not_factory_branch"; "branche \(.head.ref) hors \($pol.branch_prefix)") else empty end),
  (if ((.user.login // "") | ascii_downcase) as $a | [$pol.workers[] | ascii_downcase] | index($a) == null
   then r("not_factory_author"; "auteur \(.user.login) hors des identités de worker") else empty end),
  (if ([(.title // ""), (.body // "")] | any(test("mandat"; "i")))
   then r("owner_reserved"; "MANDAT dans le titre ou la description : merge réservé à Paul") else empty end),
  (if $want != "" and .head.sha != $want then r("head_moved"; "tête \(.head.sha), attendue \($want)") else empty end),
  (if .mergeable != true then r("not_mergeable"; "mergeable=\(.mergeable) (conflit ou calcul en cours)")
   elif .mergeable_state != "clean" then r("not_clean"; "mergeable_state=\(.mergeable_state)") else empty end)
' "$pull" >"$work/pull.tsv" || die "pull: unreadable"
while IFS=$'\t' read -r code detail; do refuse "$code" "$detail"; done <"$work/pull.tsv"

# 4. Checks requis et checks de la tête.
jq -r --arg head "$head" --slurpfile rules "$rules" '
  [$rules[0][] | select(.type == "required_status_checks") | .parameters.required_status_checks[]?] as $req
  | [.check_runs[] | select(.head_sha == $head)] as $runs
  | (if ($req | length) == 0 then "no_required_checks\taucun check requis lu dans les règles : refus" else empty end),
    ($req[] as $q
     | [$runs[] | select(.name == $q.context
                         and ($q.integration_id == null or .app.id == $q.integration_id))]
     | sort_by(.started_at // "", .id) | last
     | if . == null then "check_missing\t\($q.context) absent de la tête"
       elif .status != "completed" or .conclusion != "success"
       then "check_not_green\t\($q.context) : \(.status)/\(.conclusion)" else empty end),
    ($runs[] | select(.status != "completed") | "check_pending\t\(.name) : \(.status)"),
    ($runs[] | select(.status == "completed"
                      and (.conclusion | IN("success", "neutral", "skipped") | not))
             | "check_failed\t\(.name) : \(.conclusion)")
' "$checks" >"$work/checks.tsv" || die "checks or rules: unreadable"
while IFS=$'\t' read -r code detail; do refuse "$code" "$detail"; done <"$work/checks.tsv"

# 5. Périmètre (même conversion que pr-gate.sh : un renommage compte l'ancien chemin).
# En plus de pr-scope-check.sh, ce script ne merge que des chemins d'une LISTE AUTORISÉE fermée ; tout
# le reste est réservé à Paul (owner_reserved). Comparaison sans casse, ancien chemin d'un renommage compris :
#   - docs/**.md, hors docs/operations/optio-*, docs/decisions*, consignes d'agent ;
#   - website/docs/**.md et .mdx ;
#   - k8s/applications/<catégorie>/<app>/**.yaml|.yml pour les catégories applicatives (pas platform),
#     hors applications et segments d'outillage d'agent (agent, optio, gateway, arc, operator, harness,
#     factory) et hors noms de fichiers sensibles (kustomization, rbac, role, binding, serviceaccount,
#     networkpolicy, policy, secret, externalsecret, webhook, crd).
# Tout nom contenant « mandat » ou un segment caché est refusé même dans ces zones.
allowed_path() { # allowed_path <chemin en minuscules>
  local p=$1 base=${1##*/}
  case "/$p" in */.*) return 1 ;; esac
  case "$p" in *mandat*) return 1 ;; esac
  case "$base" in agents*.md|claude*.md) return 1 ;; esac
  case "$p" in
    docs/operations/optio-*|docs/decisions*) return 1 ;;
    docs/*.md) return 0 ;;
    website/docs/*.md|website/docs/*.mdx) return 0 ;;
    k8s/applications/platform/*) return 1 ;;
    k8s/applications/*/*/*.yaml|k8s/applications/*/*/*.yml) ;;
    *) return 1 ;;
  esac
  case "/$p/" in */*agent*/*|*/*optio*/*|*/*gateway*/*|*/*arc*/*|*/*operator*/*|*/*harness*/*|*/*factory*/*) return 1 ;; esac
  case "$base" in
    *kustomization*|*rbac*|*role*|*binding*|*serviceaccount*|*networkpolicy*|*policy*|*secret*|*webhook*|*crd*) return 1 ;;
  esac
  return 0
}
jq -r '.[] | .filename, (.previous_filename // empty)' "$files" | while IFS= read -r path; do
  lower=$(printf '%s' "$path" | tr '[:upper:]' '[:lower:]')
  allowed_path "$lower" || printf 'owner_reserved\thors de la liste autorisée, merge réservé à Paul : %s\n' "$path"
done >"$work/reserved.tsv"
# Mode de chaque fichier présent à la tête (arbre Git de la tête, non tronqué) : fichier ordinaire non
# exécutable seulement ; un lien symbolique (120000), un sous-module (160000) ou un exécutable est refusé.
jq -r --slurpfile t "$tree" --arg head "$head" '
  if ($t[0].sha != $head or $t[0].truncated != false or ($t[0].tree | type) != "array")
  then "invalid_tree"
  else ($t[0].tree | map({key: .path, value: {mode, type}}) | from_entries) as $m
    | .[] | select(.status != "removed")
    | ($m[.filename] // null) as $e
    | if $e == null then "file_mode\tfichier absent de l arbre de la tête : \(.filename)"
      elif $e.type != "blob" or $e.mode != "100644" then "file_mode\tmode \($e.mode) \($e.type) : \(.filename)"
      else empty end end' "$files" >"$work/modes.tsv" || die "tree: unreadable"
grep -qx 'invalid_tree' "$work/modes.tsv" && die "tree: head mismatch, truncated or invalid (git/trees/<head>?recursive=1)"
cat "$work/modes.tsv" >>"$work/reserved.tsv"
jq -r '.[] | select((.patch | type) != "string") | "patch_missing\tpatch absent (binaire ou trop gros) : \(.filename)"' \
  "$files" >>"$work/reserved.tsv"
while IFS=$'\t' read -r code detail; do refuse "$code" "$detail"; done <"$work/reserved.tsv"
if jq -e 'length > 0' "$files" >/dev/null; then
  jq '[ .[] | {path: .filename, additions, deletions},
        (select(.previous_filename != null) | {path: .previous_filename, additions: 0, deletions: 0}) ]' \
    "$files" >"$work/files.json" || die "files: unreadable"
  rc=0
  bash "$script_dir/pr-scope-check.sh" --files "$work/files.json" >"$work/scope" 2>&1 || rc=$?
  case "$rc" in
    0) ;;
    1)
      grep -qE '^FAIL: ' "$work/scope" || refuse scope_unreadable "pr-scope-check refuse sans raison lisible"
      if grep -qE "$RESERVED_LINE" "$work/scope"; then
        refuse owner_reserved "chemin réservé : merge réservé à Paul, jamais par ce script"
      fi
      while IFS= read -r line; do
        refuse out_of_scope "${line#FAIL: }"
      done < <(grep -E '^FAIL: ' "$work/scope" | grep -vE "$RESERVED_LINE" || true)
      ;;
    *) die "pr-scope-check failed (rc=$rc)" ;;
  esac
else
  refuse no_files "liste de fichiers vide : refus"
fi

# 6. Verdict indépendant.
jq -r --slurpfile p "$policy" --arg head "$head" --arg repo "$repo" --argjson pr "$number" \
  --arg schema "$VERDICT_SCHEMA" --arg marker "$VERDICT_MARKER" --arg task "$review_task" --arg base "$base_sha" \
  --arg esha "$env_sha" --arg enonce "$env_nonce" '
  $p[0] as $pol
  | ([$pol.reviewers[] | ascii_downcase]) as $rev
  | ([$pol.workers[] | ascii_downcase]) as $wrk
  | def decisive: .state | IN("APPROVED", "CHANGES_REQUESTED", "DISMISSED");
    def ordered: sort_by(.submitted_at // "", .id // 0);
    def verdict_lines: [(.body // "") | split("\n")[] | sub("\r$"; "") | select(startswith($marker))];
  # Un verdict signé par une identité de worker : tentative de s auto-approuver.
  ([.[] | select(((.user.login | ascii_downcase) as $l | $wrk | index($l)) != null)
        | select((verdict_lines | length) > 0)] | length) as $forged
  | (if $forged > 0 then "SECURITY\tworker_verdict\tverdict écrit par une identité de worker : ignoré" else empty end),
    (if ($rev | length) == 0
     then "NOREV\tno_independent_reviewer\taucun relecteur autorisé dans pi-merge-policy.json (seconde identité à créer)"
     else
       ([.[] | select(((.user.login | ascii_downcase) as $l | $rev | index($l)) != null) | select(decisive)]
        | ordered | last) as $last
       | if $last == null then "NOREV\tno_review\taucune revue décisive d un relecteur autorisé"
         elif $last.state != "APPROVED" then "NOREV\treview_not_approved\tdernière revue de \($last.user.login) : \($last.state)"
         elif $last.commit_id != $head then "NOREV\tstale_review\trevue sur \($last.commit_id), tête \($head)"
         else ($last | verdict_lines) as $lines
           | if ($lines | length) != 1 then "NOREV\tverdict_missing\t\($lines | length) ligne(s) \($marker) dans la revue (une exigée)"
             else ($lines[0] | ltrimstr($marker) | fromjson? // null) as $v
               | if ($v | type) != "object" then "NOREV\tverdict_invalid\tJSON du verdict illisible"
                 elif $v.schema != $schema then "NOREV\tverdict_invalid\tschema \($v.schema)"
                 elif (($v.repo // "") | ascii_downcase) != ($repo | ascii_downcase) then "NOREV\tverdict_mismatch\tdépôt \($v.repo)"
                 elif $v.pr != $pr then "NOREV\tverdict_mismatch\tPR \($v.pr)"
                 elif $v.head_sha != $head then "NOREV\tverdict_mismatch\ttête du verdict \($v.head_sha)"
                 elif $v.envelope_sha256 != $esha or $v.envelope_nonce != $enonce
                   then "NOREV\tverdict_wrong_envelope\tenveloppe du verdict différente de celle enregistrée"
                 elif $v.task_id != $task then "NOREV\tverdict_wrong_task\ttâche \($v.task_id), attendue \($task) (enregistrée par le dispatcher)"
                 elif $v.base_sha != $base then "NOREV\tverdict_base_mismatch\tbase du verdict \($v.base_sha), attendue \($base)"
                 elif $v.role != "pr-reviewer" then "NOREV\tverdict_invalid\trôle \($v.role)"
                 elif (($v.task_id // "") | type != "string" or length == 0)
                   or ((($v.envelope_sha256 // "") | tostring | test("^[a-f0-9]{64}$")) | not)
                   or ((($v.envelope_nonce // "") | tostring | test("^[a-f0-9]{32}$")) | not)
                   then "NOREV\tverdict_invalid\tprovenance absente (task_id, envelope_sha256, envelope_nonce)"
                 elif $v.verdict != "approve" then "NOREV\tverdict_not_approve\tverdict \($v.verdict)"
                 elif $v.blocking != 0 then "NOREV\tverdict_blocking\t\($v.blocking) constat(s) bloquant(s) ou champ illisible"
                 elif $v.escalate != false then "NOREV\tverdict_escalated\tescalade demandée : \($v.escalation_reason)"
                 else "OK\t\($last.user.login)\t\($last.id // "")" end
             end
         end
     end),
    # Tout refus sur la tête bloque, même suivi d une approbation : demande de changement d un
    # relecteur autorisé ou de Paul, ou verdict autre que approve publié sur la tête.
    ([.[] | select(.commit_id == $head)
          | select(((.user.login | ascii_downcase) as $l | ($rev + [$pol.owner | ascii_downcase]) | index($l)) != null)
          | select(.state == "CHANGES_REQUESTED"
                   or ([verdict_lines[] | ltrimstr($marker) | fromjson? // {} | .verdict]
                       | any(. != "approve")))]
     | if length > 0 then "NOREV\thead_changes_requested\t\(length) refus ou verdict non approve sur la tête" else empty end),
    # Refus en cours d un autre relecteur autorisé : la dernière approbation ne l efface pas.
    ([.[] | select(((.user.login | ascii_downcase) as $l | $rev | index($l)) != null) | select(decisive)]
     | group_by(.user.login | ascii_downcase) | map(ordered | last)
     | .[] | select(.state == "CHANGES_REQUESTED")
     | "NOREV\treviewer_changes_requested\tdemande de changement de \(.user.login)"),
    # Veto du propriétaire : sa dernière revue décisive demande des changements.
    ([.[] | select((.user.login | ascii_downcase) == ($pol.owner | ascii_downcase)) | select(decisive)]
     | ordered | last
     | if . != null and .state == "CHANGES_REQUESTED" then "NOREV\towner_changes_requested\tdemande de changement de \($pol.owner)" else empty end)
' "$reviews" >"$work/verdict.tsv" || die "reviews: unreadable"
reviewer=""
while IFS=$'\t' read -r kind code detail; do
  case "$kind" in
    OK) reviewer=$code ;;
    SECURITY) security=true; refuse "$code" "$detail" ;;
    NOREV) refuse "$code" "$detail" ;;
    *) die "internal: unexpected verdict line" ;;
  esac
done <"$work/verdict.tsv"

# Verdict lu dans la dernière revue décisive d un relecteur autorisé, reconstruit tel quel
# (null si absent, multiple ou illisible) : sortie de contrôle, comparée au contrat partagé.
jq -c --slurpfile p "$policy" --arg marker "$VERDICT_MARKER" '
  ([$p[0].reviewers[] | ascii_downcase]) as $rev
  | [.[] | select(((.user.login | ascii_downcase) as $l | $rev | index($l)) != null)
         | select(.state | IN("APPROVED", "CHANGES_REQUESTED", "DISMISSED"))]
  | sort_by(.submitted_at // "", .id // 0) | last
  | if . == null then null
    else [(.body // "") | split("\n")[] | sub("\r$"; "") | select(startswith($marker))]
      | if length == 1 then (.[0] | ltrimstr($marker) | fromjson? // null) else null end end
' "$reviews" >"$work/verdict.json" 2>/dev/null || echo null >"$work/verdict.json"

method=$(jq -r '.merge_method' "$policy")
command_json=$(jq -cn --arg r "$repo" --arg n "$number" --arg s "$head" --arg m "$method" \
  '["gh", "api", "-X", "PUT", "repos/\($r)/pulls/\($n)/merge", "-f", "sha=\($s)", "-f", "merge_method=\($m)"]')
count=$(wc -l <"$work/reasons.ndjson" | tr -d ' ')
if [ "$count" -eq 0 ] && [ -n "$reviewer" ]; then decision=merge; else decision=refuse; fi

emit() { # emit <décision> [objet JSON fusionné]
  local extra=${2:-}
  [ -n "$extra" ] || extra='{}'
  jq -cn --arg d "$1" --arg repo "$repo" --argjson pr "$number" --arg head "$head" \
    --argjson sec "$security" --arg reviewer "$reviewer" --argjson cmd "$command_json" \
    --argjson extra "$extra" --slurpfile reasons "$work/reasons.ndjson" \
    --slurpfile verdict "$work/verdict.json" --argjson applyok "$(jq '.apply == true' "$policy")" \
    '{decision: $d, repo: $repo, pr: $pr, head: $head, security: $sec,
      reviewer: (if $reviewer == "" then null else $reviewer end),
      reasons: $reasons, verdict: $verdict[0], apply_allowed: $applyok, command: $cmd} + $extra'
}

if [ "$decision" != merge ]; then
  emit refuse
  exit 1
fi
if [ "$apply" != true ]; then
  emit merge '{"applied":false}'
  exit 0
fi
if ! jq -e '.apply == true' "$policy" >/dev/null; then
  refuse apply_disabled "merge désactivé par pi-merge-policy.json (isolation des revues non prouvée)"
  emit refuse '{"applied":false}'
  exit 1
fi
command -v gh >/dev/null || die "gh is required for --apply"
cmd=()
while IFS= read -r arg; do cmd+=("$arg"); done < <(jq -r '.[]' <<<"$command_json")
if "${cmd[@]}" >"$work/merge.out" 2>&1; then
  emit merge '{"applied":true}'
  exit 0
fi
refuse merge_failed "$(tr '\n' ' ' <"$work/merge.out" | cut -c1-300)"
emit refuse '{"applied":false}'
exit 4
