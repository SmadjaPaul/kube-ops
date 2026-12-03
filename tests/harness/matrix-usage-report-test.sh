#!/usr/bin/env bash
# PLT-717 : test hors cluster de scripts/matrix-usage-report.sh.
#
# Le script rend un rapport déterministe d'usage de Matrix sur 30 jours à partir
# d'un instantané JSON local (contrat v1) : des compteurs agrégés, une ligne
# CHECK par contrôle, puis MATRIX_USAGE=PASS|FAIL|NOT_PROVEN|BLOCKED. Ni réseau,
# ni cluster, ni secret, ni contenu de message, ni identifiant de compte.
# Couverture : usage, contrat, types, fenêtre, données, verdicts, garde-fous.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$root/scripts/matrix-usage-report.sh"
bash_list="$root/scripts/check-bash-tests.list"

command -v jq >/dev/null || { echo "MATRIX_USAGE_REPORT=BLOCKED reason=jq_required"; exit 2; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "MATRIX_USAGE_REPORT=FAIL $*" >&2; exit 1; }
[[ -f "$script" ]] || fail "reason=missing_script path=scripts/matrix-usage-report.sh"

write() { cat >"$tmp/$1"; }
run() { rc=0; bash "$script" "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?; }
has() { grep -Fq -- "$1" "$tmp/out" || fail "reason=missing needle=$1"; }
hasnt() { if grep -Fq -- "$1" "$tmp/out"; then fail "reason=unexpected needle=$1"; fi; }
expect() { # expect <code> <needle...> : code du dernier run et needles attendus
  local want=$1
  shift
  [[ "$rc" == "$want" ]] || fail "reason=exit_code expected=$want actual=$rc"
  for needle in "$@"; do has "$needle"; done
}

write full.json <<'JSON'
{"schema":"kube-ops/matrix-usage-snapshot/v1","source":"synapse-postgres",
 "generated_at":"2026-12-03T00:00:00Z",
 "window":{"start":"2026-11-03T00:00:00Z","end":"2026-12-03T00:00:00Z"},
 "complete":true,"classification":{"source":"git-service-account-allowlist","complete":true},
 "accounts":[{"id":"@member-one:smadja.dev","kind":"human","last_seen":"2026-12-01T09:00:00Z"},
 {"id":"@member-two:smadja.dev","kind":"human","last_seen":"2026-11-20T09:00:00Z"},
 {"id":"@member-three:smadja.dev","kind":"human","last_seen":"2026-10-01T09:00:00Z"},
 {"id":"@factory-notifier:smadja.dev","kind":"agent","last_seen":"2026-11-25T07:00:00Z"},
 {"id":"@member-four:smadja.dev","kind":"human","last_seen":null}]}
JSON
write bad-schema.json <<'JSON'
{"schema":"autre/v1","source":"synapse-postgres","accounts":[]}
JSON
write broken.json <<'JSON'
{"schema":"kube-ops/matrix-usage-snapshot/v1",
JSON

# Variantes dérivées de l'instantané complet : chaque cas ne change qu'un
# champ du contrat.
jq '.accounts=[]' "$tmp/full.json" >"$tmp/empty.json"
jq 'del(.accounts[3])' "$tmp/full.json" >"$tmp/no-agent.json"
jq '.classification={"source":"none","complete":false}' "$tmp/full.json" >"$tmp/no-classification.json"
jq '.complete=false' "$tmp/full.json" >"$tmp/truncated.json"
jq '.window.start="2026-11-27T00:00:00Z"' "$tmp/full.json" >"$tmp/short-window.json"
jq '.accounts+=[{"kind":"human","last_seen":"2026-12-02T09:00:00Z"}]' "$tmp/full.json" >"$tmp/malformed.json"
# Même compte classé humain inactif et agent actif : classification contradictoire.
jq '.accounts+=[{"id":"@mixed:smadja.dev","kind":"human","last_seen":"2026-10-01T09:00:00Z"},{"id":"@mixed:smadja.dev","kind":"agent","last_seen":"2026-12-02T09:00:00Z"}]' "$tmp/full.json" >"$tmp/conflict.json"
# Doublon compatible : même compte, même classe, une seule ligne conservée.
jq '.accounts+=[{"id":"@member-one:smadja.dev","kind":"human","last_seen":"2026-12-02T09:00:00Z"}]' "$tmp/full.json" >"$tmp/duplicate.json"
# Activité postérieure à la fin couverte par l'instantané, et capture antérieure.
jq '.accounts+=[{"id":"@late:smadja.dev","kind":"human","last_seen":"2026-12-05T09:00:00Z"}]' "$tmp/full.json" >"$tmp/beyond.json"
jq '.generated_at="2026-11-01T00:00:00Z"' "$tmp/full.json" >"$tmp/early-generated.json"
# Types hors contrat : un booléen attendu, une chaîne fournie.
jq '.complete="true"' "$tmp/full.json" >"$tmp/bad-type.json"
jq '.classification.complete="true"' "$tmp/full.json" >"$tmp/bad-classification-type.json"

# --- usage et contrat invalide ------------------------------------------------
run --help; expect 0 "usage: matrix-usage-report.sh"
run --unknown-flag; expect 2; run; expect 2
run --input "$tmp/absent.json"; expect 2
[[ -s "$tmp/err" ]] || fail "reason=no_stderr usage"
run --input "$tmp/broken.json"; expect 2 "MATRIX_USAGE=BLOCKED"
run --input "$tmp/bad-schema.json"; expect 2 "MATRIX_USAGE=BLOCKED"
run --input "$tmp/bad-type.json"; expect 2 "MATRIX_USAGE=BLOCKED reason=invalid_type"
run --input "$tmp/bad-classification-type.json"; expect 2 "MATRIX_USAGE=BLOCKED reason=invalid_type"

# --- instantané complet ------------------------------------------------------
run --input "$tmp/full.json"
expect 0 "MATRIX_USAGE_REPORT" "source=synapse-postgres" \
  "MATRIX_USAGE_COUNTS accounts=5 active=3 human=2 agent=1 unknown=0 no_date=1 outside=1 future=0 malformed=0 duplicates=0 conflicts=0 beyond=0" \
  "CHECK matrix-usage-window PASS" "CHECK matrix-usage-data PASS" "CHECK matrix-usage-split PASS" \
  "CHECK matrix-usage-members PASS active=2 required=2" "CHECK matrix-usage-agents PASS active=1 required=1" "MATRIX_USAGE=PASS"
cp "$tmp/out" "$tmp/out-first"; run --input "$tmp/full.json"; expect 0
cmp -s "$tmp/out" "$tmp/out-first" || fail "reason=not_deterministic"
# Aucun identifiant de compte, aucun contenu de message dans le rapport.
for needle in member-one member-two member-three member-four factory-notifier mixed smadja.dev; do hasnt "$needle"; done

# --- fenêtre -----------------------------------------------------------------
run --input "$tmp/short-window.json"; expect 2 "CHECK matrix-usage-window FAIL" "MATRIX_USAGE=NOT_PROVEN"
run --input "$tmp/full.json" --end 2026-12-10T00:00:00Z; expect 2 "CHECK matrix-usage-window FAIL"
run --input "$tmp/full.json" --window-days 7
expect 1 "MATRIX_USAGE_COUNTS accounts=5 active=1 human=1 agent=0" "MATRIX_USAGE=FAIL"
# Fenêtre antérieure à la fin de l'instantané : non mesurable, ni PASS ni FAIL.
run --input "$tmp/full.json" --window-days 7 --end 2026-11-20T00:00:00Z
expect 2 "CHECK matrix-usage-window FAIL reason=window_not_measurable" "MATRIX_USAGE=NOT_PROVEN"

# --- données manquantes ------------------------------------------------------
run --input "$tmp/truncated.json"; expect 2 "CHECK matrix-usage-data FAIL" "MATRIX_USAGE=NOT_PROVEN"
run --input "$tmp/no-classification.json"
expect 2 "CHECK matrix-usage-split FAIL" "CHECK matrix-usage-members NOT_PROVEN" "MATRIX_USAGE=NOT_PROVEN"
run --input "$tmp/malformed.json"; expect 2 "CHECK matrix-usage-data FAIL" "MATRIX_USAGE=NOT_PROVEN"
run --input "$tmp/beyond.json"; expect 2 "beyond=1" "CHECK matrix-usage-data FAIL reason=activity_after_snapshot_end" "MATRIX_USAGE=NOT_PROVEN"
run --input "$tmp/early-generated.json"; expect 2 "CHECK matrix-usage-data FAIL reason=generated_at_before_window_end" "MATRIX_USAGE=NOT_PROVEN"

# --- classification contradictoire ------------------------------------------
run --input "$tmp/conflict.json"; expect 2 "MATRIX_USAGE_COUNTS accounts=6 active=4 human=2 agent=1 unknown=1" "duplicates=1 conflicts=1" \
  "CHECK matrix-usage-split FAIL reason=conflicting_classification" "MATRIX_USAGE=NOT_PROVEN"
run --input "$tmp/duplicate.json"; expect 0 "duplicates=1 conflicts=0" "human=2 agent=1" "MATRIX_USAGE=PASS"

# --- verdicts ----------------------------------------------------------------
run --input "$tmp/no-agent.json"
expect 1 "CHECK matrix-usage-members PASS active=2 required=2" "CHECK matrix-usage-agents FAIL active=0 required=1" "MATRIX_USAGE=FAIL"
run --input "$tmp/empty.json"; expect 1 "MATRIX_USAGE_COUNTS accounts=0 active=0 human=0 agent=0" "MATRIX_USAGE=FAIL"
run --input "$tmp/full.json" --min-members 3
expect 1 "CHECK matrix-usage-members FAIL active=2 required=3" "MATRIX_USAGE=FAIL"

# --- garde-fous --------------------------------------------------------------
grep -qx 'tests/harness/matrix-usage-report-test.sh' "$bash_list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"
grep -qE '\b(curl|wget|kubectl|ssh)\b' "$script" && fail "reason=network_or_cluster_call_detected"

echo "MATRIX_USAGE_REPORT=PASS cases=24"
