#!/usr/bin/env bash
# PLT-1044 : liste, en Markdown, les jobs GitHub Actions passes de rouge a vert sur le meme commit
# (meme workflow, meme SHA, meme nom de job) : relance d'un run, ou autre run du meme commit.
# Lecture seule : uniquement des GET via `gh api`. Rien n'est relance, desactive ni bloque.
#
# Usage : bash scripts/flaky-jobs-report.sh [jours]   (defaut 14 ; depot courant, ou GH_REPO=proprietaire/nom)
set -euo pipefail

days="${1:-14}"
[[ "$days" =~ ^[1-9][0-9]*$ ]] || { echo "usage: $0 [jours]" >&2; exit 2; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/flaky-jobs.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
since="$(jq -rn --argjson d "$days" '(now - $d * 86400) | todate')"

# Sans le filtre `created` : avec un filtre, l'API s'arrete a 1000 resultats.
page=1
: >"$tmp/runs.jsonl"
while :; do
  gh api "repos/{owner}/{repo}/actions/runs?per_page=100&page=$page" >"$tmp/page.json"
  jq -c --arg since "$since" '.workflow_runs[] | select(.created_at >= $since)
    | {id, workflow_id, name, head_sha, conclusion, run_attempt}' "$tmp/page.json" >>"$tmp/runs.jsonl"
  jq -e --arg since "$since" '(.workflow_runs | length) > 0 and .workflow_runs[-1].created_at >= $since' \
    "$tmp/page.json" >/dev/null || break
  page=$((page + 1))
done

# Seuls ces runs peuvent cacher un passage rouge vers vert : leurs jobs sont lus.
jq -rs 'unique_by(.id) | group_by([.workflow_id, .head_sha])[]
  | (length > 1 and any(.[]; .conclusion | IN("failure", "timed_out", "cancelled"))) as $multi
  | .[] | select($multi or .run_attempt > 1) | [.id, .head_sha, .name] | @tsv' \
  "$tmp/runs.jsonl" >"$tmp/candidates.tsv"

: >"$tmp/jobs.jsonl"
while IFS=$'\t' read -r id sha workflow; do
  gh api --paginate "repos/{owner}/{repo}/actions/runs/$id/jobs?filter=all&per_page=100" </dev/null >"$tmp/jobs.json"
  jq -c --arg sha "$sha" --arg workflow "$workflow" '.jobs[]
    | select(.conclusion | IN("success", "failure", "timed_out"))
    | {sha: $sha, workflow: $workflow, job: .name, run: .run_id, ok: (.conclusion == "success"),
       at: .completed_at, url: .html_url,
       steps: [.steps[]? | select(.conclusion == "failure") | .name]}' "$tmp/jobs.json" >>"$tmp/jobs.jsonl"
done <"$tmp/candidates.tsv"

jq -rs --arg since "${since%T*}" --arg days "$days" \
  --argjson total "$(jq -s 'unique_by(.id) | length' "$tmp/runs.jsonl")" '
  def cell: gsub("\\|"; "\\|");
  # Un cas = un (workflow, job, SHA) avec un echec suivi d un succes, dans l ordre des fins (les runs peuvent se chevaucher).
  [ group_by([.workflow, .job, .sha])[]
    | sort_by(.at) as $g
    | [$g[] | select(.ok | not)] as $red
    | select(($red | length) > 0 and any($g[]; .ok and .at > $red[0].at))
    | $red[0] as $first
    | {workflow: $first.workflow, job: $first.job, at: $red[-1].at, url: $red[-1].url,
       fails: ($red | unique_by([.run, .at]) | length),
       rerun: any($g[]; .ok and .run == $first.run and .at > $first.at),
       steps: [$red[].steps[]]} ] as $cases
  | [ $cases | group_by([.workflow, .job])[]
      | {workflow: .[0].workflow, job: .[0].job, n: length, rerun: ([.[] | select(.rerun)] | length),
         fails: (map(.fails) | add), last: (max_by(.at) | .url),
         steps: ([.[].steps[]] | group_by(.) | sort_by(-length) | .[:2] | map("\(.[0]) (\(length))") | join(", "))} ]
  | sort_by(-.n, -.rerun, .workflow, .job)
  | "# Jobs passes de rouge a vert sur un meme commit",
    "",
    "Fenetre : \($days) jours (depuis le \($since)). Runs lus : \($total). Jobs listes : \(length).",
    "",
    "- `Commits` : nombre de SHA ou le job a echoue puis reussi.",
    "- `dont relance` : succes dans une relance du meme run, donc code identique. Sinon, autre run du meme SHA : la base ou le texte de la PR ont pu changer.",
    "- Un cas n est pas une preuve d instabilite : lire le journal du run.",
    "",
    if length == 0 then "Aucun cas."
    else
      "| Workflow | Job | Commits | dont relance | Echecs | Etapes en echec | Dernier echec |",
      "| --- | --- | ---: | ---: | ---: | --- | --- |",
      (.[] | "| \(.workflow | cell) | \(.job | cell) | \(.n) | \(.rerun) | \(.fails) | \(.steps | cell) | [run](\(.last)) |")
    end' "$tmp/jobs.jsonl"
echo "runs=$(wc -l <"$tmp/runs.jsonl" | tr -d ' ') candidats=$(wc -l <"$tmp/candidates.tsv" | tr -d ' ') pages=$page" >&2
