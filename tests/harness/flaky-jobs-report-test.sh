#!/usr/bin/env bash
# PLT-1044 : scripts/flaky-jobs-report.sh sur des donnees fictives (faux `gh`), sans reseau.
# Listes : relance rouge puis verte ; deux runs d'un meme SHA. Absents : toujours rouge, vert puis
# rouge, commit different (le code a change), run annule sans echec. La pagination est suivie, et une
# erreur d'API rend un code non nul (jamais une liste partielle).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/flaky-jobs-report.sh"
fail() { echo "FLAKY_JOBS_REPORT=FAIL $*" >&2; exit 1; }
command -v jq >/dev/null || { echo "FLAKY_JOBS_REPORT=BLOCKED reason=jq_required"; exit 2; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/flaky-jobs-report-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'SH'
#!/usr/bin/env bash
url="${!#}"
printf '%s\n' "$url" >>"$FIX/calls"
[[ "${FAKE_GH_FAIL:-}" != "" && "$url" == *"$FAKE_GH_FAIL"* ]] && exit 1
case "$url" in
  *"/jobs?"*) id="${url#*actions/runs/}"; cat "$FIX/jobs-${id%%/*}.json" ;;
  *) cat "$FIX/runs-${url##*page=}.json" ;;
esac
SH
chmod +x "$tmp/bin/gh"

run() { # <id> <sha> <conclusion> [attempt] [jours d'age]
  jq -n --argjson id "$1" --arg sha "$2" --arg c "$3" --argjson a "${4:-1}" --argjson age "${5:-1}" \
    '{id: $id, workflow_id: 1, name: "CI", head_sha: $sha, conclusion: $c, run_attempt: $a,
      created_at: ((now - $age * 86400) | todate)}'
}
job() { # <run> <nom> <conclusion> <heure de debut> [heure de fin]
  jq -n --argjson run "$1" --arg n "$2" --arg c "$3" --arg h "$4" --arg e "${5:-$4}" \
    '{run_id: $run, name: $n, conclusion: $c, started_at: "2026-01-01T\($h):00:00Z", completed_at: "2026-01-01T\($e):30:00Z",
      html_url: "https://example.invalid/\($run)/\($n)",
      steps: (if $c == "failure" then [{name: "etape | \($n)", conclusion: "failure"}] else [] end)}'
}
job_file() { jq -s '{jobs: .}' >"$tmp/jobs-$1.json"; }

{ run 10 aaa success 2; run 20 bbb failure; run 21 bbb success; run 30 ccc failure; run 31 ccc failure; } |
  jq -s '{workflow_runs: .}' >"$tmp/runs-1.json"
{ run 40 ddd success; run 41 ddd failure; run 50 eee failure; run 51 fff success
  run 60 ggg cancelled; run 61 ggg success; run 80 iii failure; run 81 iii success
  run 70 hhh success 2 30; } |
  jq -s '{workflow_runs: .}' >"$tmp/runs-2.json"

{ job 10 relance failure 01; job 10 relance success 02; job 10 stable success 01; } | job_file 10
job 20 deux-runs failure 01 | job_file 20
# Second echec avant le succes : la colonne « Dernier echec » le designe.
{ job 21 deux-runs failure 02; job 21 deux-runs success 03; } | job_file 21
job 30 toujours-rouge failure 01 | job_file 30
job 31 toujours-rouge failure 02 | job_file 31
job 40 vert-puis-rouge success 01 | job_file 40
job 41 vert-puis-rouge failure 02 | job_file 41
job 60 annule cancelled 01 | job_file 60
job 61 annule success 02 | job_file 61
# Deux runs qui se chevauchent : le succes finit avant l echec, ce n est pas un passage rouge vers vert.
job 80 chevauche failure 01 05 | job_file 80
job 81 chevauche success 02 03 | job_file 81

out="$(FIX="$tmp" PATH="$tmp/bin:$PATH" bash "$script" 2>"$tmp/err")" || fail "reason=script_failed $(cat "$tmp/err")"

grep -qF 'Fenetre : 14 jours' <<<"$out" || fail "reason=window"
grep -qF 'Runs lus : 13. Jobs listes : 2.' <<<"$out" || fail "reason=counts out=$out"
grep -qF '| CI | relance | 1 | 1 | 1 | etape \| relance (1) | [run](https://example.invalid/10/relance) |' <<<"$out" ||
  fail "reason=rerun_row out=$out"
grep -qF '| CI | deux-runs | 1 | 0 | 2 | etape \| deux-runs (2) | [run](https://example.invalid/21/deux-runs) |' <<<"$out" ||
  fail "reason=two_runs_row out=$out"
for absent in stable toujours-rouge vert-puis-rouge annule chevauche; do
  if grep -qF "$absent" <<<"$out"; then fail "reason=listed job=$absent"; fi
done
grep -q 'page=2$' "$tmp/calls" || fail "reason=no_pagination"
# Un SHA a un seul run sans relance n'est pas lu.
if grep -qE 'runs/(50|51|70)/jobs' "$tmp/calls"; then fail "reason=useless_jobs_call"; fi

for broken in 'page=2' 'runs/20/jobs'; do
  if FIX="$tmp" PATH="$tmp/bin:$PATH" FAKE_GH_FAIL="$broken" bash "$script" >"$tmp/partial" 2>/dev/null; then
    fail "reason=api_error_ignored url=$broken"
  fi
  [[ ! -s "$tmp/partial" ]] || fail "reason=partial_output url=$broken"
done

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$script" "${BASH_SOURCE[0]}" || fail "reason=shellcheck_failed"
fi

echo "FLAKY_JOBS_REPORT=PASS"
