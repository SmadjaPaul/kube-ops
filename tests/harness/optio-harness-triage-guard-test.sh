#!/usr/bin/env bash
# PLT-979 : contrat hors réseau de la garde du passage hebdomadaire /harness-triage.
#
# Le test joue scripts/optio/harness-triage-guard.py sur des rapports synthétiques : un passage
# conforme est accepté et marque ses frictions ; un seuil non atteint, un doublon, une friction déjà
# traitée ou absente du stock, un quatrième item, un titre, une cible ou des jetons hors budget sont
# refusés, et sur un seul défaut rien n'est accepté ni marqué ; un rapport ou un stock illisible
# arrête le passage (code 2), jamais rendu comme un passage vide. Les plafonds du document restent
# ceux du script. Lecture seule : mktemp, aucun réseau, aucun port fixe, aucune écriture au dépôt.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$repo_root/scripts/optio/harness-triage-guard.py"
doc="$repo_root/docs/operations/optio-harness-triage.md"
bash_list="$repo_root/scripts/check-bash-tests.list"
ci_list="$repo_root/scripts/check-bash-tests-ci.list"

command -v jq >/dev/null || { echo "OPTIO_HARNESS_TRIAGE_GUARD=BLOCKED reason=jq_required"; exit 2; }
command -v python3 >/dev/null || { echo "OPTIO_HARNESS_TRIAGE_GUARD=BLOCKED reason=python3_required"; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() { echo "OPTIO_HARNESS_TRIAGE_GUARD=FAIL $*" >&2; exit 1; }

[[ -f "$script" ]] || fail "reason=missing_script path=$script"
[[ -f "$doc" ]] || fail "reason=missing_doc path=$doc"
grep -qx 'tests/harness/optio-harness-triage-guard-test.sh' "$bash_list" || fail "reason=not_listed_local"
grep -qx 'tests/harness/optio-harness-triage-guard-test.sh' "$ci_list" || fail "reason=not_listed_ci"
if grep -nE '\b(urllib|requests|httpx|socket|subprocess|curl|wget)\b|https?://' "$script" >/dev/null; then
  fail "reason=network_call_detected"
fi

# La définition du travail porte les mêmes plafonds que la garde : changer l'un sans l'autre
# laisserait deux vérités.
defaut() { sed -n "s/^$1 = \([0-9][0-9]*\)$/\1/p" "$script" | head -1; }
for couple in MAX_ITEMS--max-items BUDGET_TOKENS--budget-tokens \
  MIN_OCCURRENCES--min-occurrences MIN_SESSIONS--min-sessions; do
  valeur="$(defaut "${couple%%--*}")"
  [[ -n "$valeur" ]] || fail "reason=missing_default constante=${couple%%--*}"
  grep -qF "[--${couple#*--} $valeur]" "$doc" ||
    fail "reason=doc_default_out_of_sync option=--${couple#*--} valeur=$valeur"
done

# run_guard <rapport> <stock> [options...] : code, JSON dans $tmp/out.json, stderr dans $tmp/err.
run_guard() {
  local report="$1" stock="$2" rc=0
  shift 2
  out="$(python3 "$script" --input "$report" --stock "$stock" "$@" 2>"$tmp/err")" || rc=$?
  printf '%s' "$out" >"$tmp/out.json"
  rc_guard="$rc"
}
expect_rc() {
  [ "$rc_guard" = "$1" ] ||
    fail "reason=unexpected_rc want=$1 got=$rc_guard report=$(jq -c . "$tmp/out.json" 2>/dev/null || echo none)"
}
expect_finding() {
  jq -e --arg code "$1" '[.findings[] | select(.code == $code)] | length >= 1' "$tmp/out.json" >/dev/null ||
    fail "reason=missing_finding code=$1 findings=$(jq -c '.findings' "$tmp/out.json")"
}
expect_nothing_written() { # aucun défaut ne doit laisser d'écriture ni de marquage
  jq -e '.accepted == [] and .markTreated == []' "$tmp/out.json" >/dev/null ||
    fail "reason=refused_pass_still_writes out=$(jq -c . "$tmp/out.json")"
}

# Stock synthétique : f <sig> <lignes> <sessions distinctes> [champs jq de la première ligne].
f() {
  jq -nc --arg sig "$1" --argjson n "$2" --argjson s "$3" "range(\$n) | {sig: \$sig, ts: \"2026-12-0\(. + 1)T00:00:00Z\",
    correlation: {session_id: \"s\(. % \$s)\"}} + if . == 0 then {status: \"new\"} + (${4:-{\}}) else {kind: \"occurrence\"} end"
}
{
  f F-7 9 9 '{status: "diagnosed", status_ts: "2026-12-01T00:00:00Z"}'
  f F-101 2 1; f F-102 1 1
  f F-201 2 2
  f F-301 2 1
  for sig in 401 402 501 502 601 602 603 604 701 702 703 901 902; do f "F-$sig" 3 3; done
} >"$tmp/stock.jsonl"

# 1. Passage conforme : seuil atteint par les occurrences de deux frictions d'une seule session.
jq -n '{week: "2026-W02", tokensUsed: 120000, items: [{title: "Frictions de la file", target: "ticket",
  repo: "kube-ops", frictions: ["F-101", "F-102"]}]}' >"$tmp/clean.json"
run_guard "$tmp/clean.json" "$tmp/stock.jsonl"
expect_rc 0
jq -e '.counts == {items: 1, valid: 1, accepted: 1, defaut: 0} and .findings == []
  and .accepted[0].frictions == ["F-101", "F-102"] and .accepted[0].occurrences == 3 and .accepted[0].sessions == 1
  and .markTreated == ["F-101", "F-102"]' \
  "$tmp/out.json" >/dev/null || fail "reason=clean_pass_not_accepted out=$(jq -c . "$tmp/out.json")"

# Sortie stable : deux exécutions donnent le même octet.
cp "$tmp/out.json" "$tmp/run1.json"
run_guard "$tmp/clean.json" "$tmp/stock.jsonl"
cmp -s "$tmp/run1.json" "$tmp/out.json" || fail "reason=unstable_output"

# 2. Seuil atteint par les sessions seules (occurrences sous le seuil).
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "Frictions de revue", target: "pr",
  repo: "agent-harness", frictions: ["F-201"]}]}' >"$tmp/sessions.json"
run_guard "$tmp/sessions.json" "$tmp/stock.jsonl"
expect_rc 0
jq -e '.markTreated == ["F-201"] and .accepted[0].target == "pr"' "$tmp/out.json" >/dev/null ||
  fail "reason=sessions_threshold_refused"

# 3. Seuil non atteint : l'item est refusé, rien n'est marqué.
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "Bruit isolé", target: "ticket",
  repo: "kube-ops", frictions: ["F-301"]}]}' >"$tmp/threshold.json"
run_guard "$tmp/threshold.json" "$tmp/stock.jsonl"
expect_rc 1
expect_finding seuil-non-atteint
expect_nothing_written
# Un rapport ne déclare pas ses compteurs : seul le stock compte, et une friction inventée est refusée.
jq '.items[0] += {occurrences: 3, sessions: 9}' "$tmp/threshold.json" >"$tmp/declare.json"
run_guard "$tmp/declare.json" "$tmp/stock.jsonl"
expect_rc 1
expect_finding seuil-non-atteint
expect_nothing_written
jq '.items[0].frictions = ["F-999"]' "$tmp/declare.json" >"$tmp/inconnue.json"
run_guard "$tmp/inconnue.json" "$tmp/stock.jsonl"
expect_rc 1
expect_finding friction-inconnue
expect_nothing_written

# 4. Doublons : la même friction dans deux items, ou deux fois dans le même item.
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "Doublon A", target: "ticket", repo: "kube-ops", frictions: ["F-401"]}, {title: "Doublon B", target: "ticket", repo: "agent-harness", frictions: ["F-401"]}]}' >"$tmp/dupes.json"
run_guard "$tmp/dupes.json" "$tmp/stock.jsonl"
expect_rc 1
expect_finding friction-en-double
expect_nothing_written
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "Doublon interne", target: "ticket",
  repo: "kube-ops", frictions: ["F-402", "F-402"]}]}' >"$tmp/dupe-item.json"
run_guard "$tmp/dupe-item.json" "$tmp/stock.jsonl"
expect_rc 1
expect_finding friction-en-double

# 5. Friction déjà traitée : jamais un second ticket, même avec un item valable à côté.
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "Second ticket pour F-7", target: "ticket", repo: "kube-ops", frictions: ["F-7", "F-501"]}, {title: "Item valable", target: "pr", repo: "website", frictions: ["F-502"]}]}' >"$tmp/treated-hit.json"
run_guard "$tmp/treated-hit.json" "$tmp/stock.jsonl"
expect_rc 1
expect_finding friction-deja-traitee
expect_nothing_written
jq -e '.counts.valid == 1' "$tmp/out.json" >/dev/null || fail "reason=valid_item_not_counted"

# 6. Plafond par passage : un quatrième item est refusé, trois passent, l'option règle le plafond.
items='[1, 2, 3, 4] | map({title: ("Item " + tostring), target: "ticket", repo: "kube-ops", frictions: [("F-60" + tostring)]})'
jq -n --argjson four "$(jq -n "$items")" '{week: "2026-W04", tokensUsed: 2000, items: $four}' >"$tmp/four.json"
run_guard "$tmp/four.json" "$tmp/stock.jsonl"
expect_rc 1
expect_finding trop-de-tickets
expect_nothing_written
items='[1, 2, 3] | map({title: ("Item " + tostring), target: "ticket", repo: "kube-ops", frictions: [("F-70" + tostring)]})'
jq -n --argjson three "$(jq -n "$items")" '{week: "2026-W02", tokensUsed: 2000, items: $three}' >"$tmp/three.json"
run_guard "$tmp/three.json" "$tmp/stock.jsonl"
expect_rc 0
jq -e '.counts.accepted == 3 and .markTreated == ["F-701", "F-702", "F-703"]' "$tmp/out.json" >/dev/null ||
  fail "reason=three_items_refused"
run_guard "$tmp/three.json" "$tmp/stock.jsonl" --max-items 2
expect_rc 1
expect_finding trop-de-tickets

# 7. Titre, cible et identifiants doivent être exploitables.
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "  ", target: "issue", repo: "kube-ops", frictions: ["F-801", ""]}]}' >"$tmp/shape.json"
run_guard "$tmp/shape.json" "$tmp/stock.jsonl"
expect_rc 1
for code in titre-absent cible-inconnue friction-sans-identifiant friction-inconnue; do
  expect_finding "$code"
done
expect_nothing_written
jq -n '{week: "2026-W02", tokensUsed: 1000, items: ["pas un objet"]}' >"$tmp/not-object-item.json"
run_guard "$tmp/not-object-item.json" "$tmp/stock.jsonl"
expect_rc 1
expect_finding entree-invalide
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "Sans friction", target: "ticket", repo: "kube-ops", frictions: []}]}' >"$tmp/no-friction.json"
run_guard "$tmp/no-friction.json" "$tmp/stock.jsonl"
expect_rc 1
expect_finding friction-sans-identifiant

# 8. Budget et coût du passage : noté, et sous le plafond.
jq -n '{week: "2026-W02", tokensUsed: 300001, items: [{title: "Trop cher", target: "ticket", repo: "kube-ops", frictions: ["F-901"]}]}' >"$tmp/over.json"
run_guard "$tmp/over.json" "$tmp/stock.jsonl"
expect_rc 1
expect_finding jetons-depasses
run_guard "$tmp/over.json" "$tmp/stock.jsonl" --budget-tokens 400000
expect_rc 0
jq -n '{week: "2026-W02", items: [{title: "Coût non noté", target: "ticket", repo: "kube-ops", frictions: ["F-902"]}]}' >"$tmp/no-cost.json"
run_guard "$tmp/no-cost.json" "$tmp/stock.jsonl"
expect_rc 1
expect_finding jetons-absents
jq '.tokensUsed = 0' "$tmp/clean.json" >"$tmp/zero-cost.json"
run_guard "$tmp/zero-cost.json" "$tmp/stock.jsonl"
expect_rc 1
expect_finding jetons-absents
jq -n '{tokensUsed: 1000, items: []}' >"$tmp/no-week.json"
run_guard "$tmp/no-week.json" "$tmp/stock.jsonl"
expect_rc 1
expect_finding semaine-invalide
for week in '"semaine prochaine"' '"2026-W00"' '"2025-W53"' '"2026-W2"' '"2026-W02\n"' 202602; do
  jq --argjson week "$week" '.week = $week' "$tmp/clean.json" >"$tmp/week.json"
  run_guard "$tmp/week.json" "$tmp/stock.jsonl"
  expect_rc 1
  expect_finding semaine-invalide
  expect_nothing_written
done
jq '.week = "2026-W53"' "$tmp/clean.json" >"$tmp/week.json"
run_guard "$tmp/week.json" "$tmp/stock.jsonl"
expect_rc 0
for repo in null '""' '"  "' '"a b"' '".."' 3; do
  jq --argjson repo "$repo" '.items[0].repo = $repo' "$tmp/clean.json" >"$tmp/repo.json"
  run_guard "$tmp/repo.json" "$tmp/stock.jsonl"
  expect_rc 1
  expect_finding depot-invalide
  expect_nothing_written
done

# Un passage sans rien au-dessus du seuil est valide : rien à écrire, rien à marquer.
jq -n '{week: "2026-W02", tokensUsed: 900, items: []}' >"$tmp/empty.json"
run_guard "$tmp/empty.json" "$tmp/stock.jsonl"
expect_rc 0
expect_nothing_written

# 9. Entrées illisibles : jamais rendues comme un passage vide ou propre.
jq -n '{week: "2026-W02", tokensUsed: 1}' >"$tmp/no-items.json"
printf '{' >"$tmp/broken.json"
printf '[{"week": "2026-W02"}]' >"$tmp/not-object.json"
for bad in broken no-items not-object; do
  run_guard "$tmp/$bad.json" "$tmp/stock.jsonl"
  expect_rc 2
done
# Stock absent, vide, tronqué ou mal formé : le passage s'arrête, sinon un doublon serait publié.
run_guard "$tmp/clean.json" "$tmp/absent.jsonl"
expect_rc 2
n=0
for bad in '' '{"sig":' '["F-7"]' '7' '{"sig":"F-101"}' '{"ts":"2026-12-01T00:00:00Z"}' '{"sig":7,"ts":"2026-12-01T00:00:00Z"}' \
  '{"sig":"F-101","ts":"2026-12-01T00:00:00Z","correlation":"x"}' \
  '{"sig":"F-7","ts":"2026-12-09T02:00:00+02:00","kind":"occurrence"}' '{"sig":"F-7","ts":"hier","kind":"occurrence"}' \
  '{"sig":"F-7","ts":"2026-12-9T00:00:00Z","kind":"occurrence"}' \
  '{"sig":"F-7","ts":"2026-12-01T00:00:00Z","status":"fixed","status_ts":"2026-12-05"}' \
  '{"sig":"F-7","ts":"2026-12-01T00:00:00Z","status":"fixed","status_ts":0}'; do
  n=$((n + 1))
  { cat "$tmp/stock.jsonl"; printf '%s\n' "$bad"; } >"$tmp/stock-bad-$n.jsonl"
  [[ -n "$bad" ]] || : >"$tmp/stock-bad-$n.jsonl"
  run_guard "$tmp/clean.json" "$tmp/stock-bad-$n.jsonl"
  expect_rc 2
done
# Plusieurs fichiers mensuels forment un seul stock.
head -n 11 "$tmp/stock.jsonl" >"$tmp/mois-1.jsonl"
tail -n +12 "$tmp/stock.jsonl" >"$tmp/mois-2.jsonl"
run_guard "$tmp/clean.json" "$tmp/mois-1.jsonl" "$tmp/mois-2.jsonl"
expect_rc 0

# 10. Frictions traitées, lues dans le stock : `diagnosed`, `issue` et `garde` le restent ; une récidive
# (occurrence après le correctif) redevient traitable, et seules ses occurrences récentes comptent.
cat >"$tmp/etats.jsonl" <<'JSONL'
{"sig":"neuve","ts":"2026-12-01T00:00:00Z","status":"new"}
{"sig":"sans-date","ts":"2026-12-01T00:00:00Z","status":"fixed"}
{"sig":"calme","ts":"2026-12-01T00:00:00Z","status":"fixed","status_ts":"2026-12-05T00:00:00Z"}
{"sig":"calme","ts":"2026-12-04T00:00:00Z","kind":"occurrence"}
{"sig":"recidive","ts":"2026-12-01T00:00:00Z","status":"fixed","status_ts":"2026-12-05T00:00:00Z"}
{"sig":"recidive","ts":"2026-12-04T00:00:00Z","kind":"occurrence"}
{"sig":"recidive","ts":"2026-12-06T00:00:00Z","kind":"occurrence"}
{"sig":"meme-instant","ts":"2026-12-01T00:00:00Z","status":"fixed","status_ts":"2026-12-05T00:00:00Z"}
{"sig":"meme-instant","ts":"2026-12-05T00:00:00Z","kind":"occurrence"}
{"sig":"deux-etats","ts":"2026-12-01T00:00:00Z","status":"diagnosed","status_ts":"2026-12-02T00:00:00Z"}
{"sig":"deux-etats","ts":"2026-12-01T00:00:00Z","status":"fixed","status_ts":"2026-12-05T00:00:00Z"}
{"sig":"deux-etats","ts":"2026-12-06T00:00:00Z","kind":"occurrence"}
{"sig":"ticket","ts":"2026-12-01T00:00:00Z","status":"diagnosed","status_ts":"2026-12-05T00:00:00Z"}
{"sig":"ticket","ts":"2026-12-06T00:00:00Z","kind":"occurrence"}
{"sig":"issue","ts":"2026-12-01T00:00:00Z","status":"issue"}
{"sig":"garde","ts":"2026-12-01T00:00:00Z","status":"garde"}
JSONL
jq '.items[0].frictions = ["recidive", "neuve", "deux-etats"]' "$tmp/clean.json" >"$tmp/recidive.json"
run_guard "$tmp/recidive.json" "$tmp/etats.jsonl"
expect_rc 0
jq -e '.accepted[0].occurrences == 3 and .accepted[0].sessions == 0' "$tmp/out.json" >/dev/null || fail "reason=recurrence_count"
for sig in calme garde issue meme-instant sans-date ticket; do
  jq --arg sig "$sig" '.items[0].frictions = [$sig]' "$tmp/clean.json" >"$tmp/deja.json"
  run_guard "$tmp/deja.json" "$tmp/etats.jsonl"
  expect_rc 1
  expect_finding friction-deja-traitee
done

# 11. La commande du document porte les options de la garde.
grep -qF 'python3 -I /tmp/harness-triage-guard.py --input /tmp/harness-triage-rapport.json --stock frictions/*.jsonl' "$doc" ||
  fail "reason=doc_command_out_of_sync"

echo "OPTIO_HARNESS_TRIAGE_GUARD=PASS"
