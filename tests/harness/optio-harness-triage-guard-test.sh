#!/usr/bin/env bash
# PLT-979 : contrat hors réseau de la garde du passage hebdomadaire /harness-triage.
#
# Le test joue scripts/optio/harness-triage-guard.py sur des rapports synthétiques : un passage
# conforme est accepté et marque ses frictions ; un seuil non atteint, un doublon, une friction déjà
# traitée, un quatrième item, un titre, une cible, des compteurs ou des jetons hors budget sont
# refusés, et sur un seul défaut rien n'est accepté ni marqué ; un rapport ou un registre illisible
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

# run_guard <rapport> <registre> [options...] : code, JSON dans $tmp/out.json, stderr dans $tmp/err.
run_guard() {
  local report="$1" ledger="$2" rc=0
  shift 2
  out="$(python3 "$script" --input "$report" --treated "$ledger" "$@" 2>"$tmp/err")" || rc=$?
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

# Registre des frictions traitées : liste JSON, objet, texte par ligne, ou vide.
printf '["F-7", "F-8"]\n' >"$tmp/treated.json"
printf '{"treated": ["F-7"]}\n' >"$tmp/treated-obj.json"
printf '# registre\nF-7\t2025-12-13\n\nF-8\n' >"$tmp/treated.txt"
printf '[]\n' >"$tmp/vide.json"

# 1. Passage conforme : seuil atteint par les occurrences, une friction déjà traitée non citée.
jq -n '{week: "2026-W02", tokensUsed: 120000, items: [{title: "Frictions de la file", target: "ticket",
  repo: "kube-ops", frictions: ["F-101", "F-102"], occurrences: 3, sessions: 1}]}' >"$tmp/clean.json"
run_guard "$tmp/clean.json" "$tmp/treated.json"
expect_rc 0
jq -e '.counts == {items: 1, valid: 1, accepted: 1, defaut: 0} and .findings == []
  and .accepted[0].frictions == ["F-101", "F-102"] and .markTreated == ["F-101", "F-102"]' \
  "$tmp/out.json" >/dev/null || fail "reason=clean_pass_not_accepted out=$(jq -c . "$tmp/out.json")"

# Sortie stable : deux exécutions donnent le même octet.
cp "$tmp/out.json" "$tmp/run1.json"
run_guard "$tmp/clean.json" "$tmp/treated.json"
cmp -s "$tmp/run1.json" "$tmp/out.json" || fail "reason=unstable_output"

# Registre en objet ou en texte : même verdict qu'une liste JSON.
for ledger in "$tmp/treated-obj.json" "$tmp/treated.txt"; do
  run_guard "$tmp/clean.json" "$ledger"
  expect_rc 0
  jq -e '.markTreated == ["F-101", "F-102"]' "$tmp/out.json" >/dev/null ||
    fail "reason=treated_shape_not_read ledger=$(basename "$ledger")"
done

# 2. Seuil atteint par les sessions seules (occurrences sous le seuil).
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "Frictions de revue", target: "pr",
  repo: "agent-harness", frictions: ["F-201"], occurrences: 1, sessions: 2}]}' >"$tmp/sessions.json"
run_guard "$tmp/sessions.json" "$tmp/vide.json"
expect_rc 0
jq -e '.markTreated == ["F-201"] and .accepted[0].target == "pr"' "$tmp/out.json" >/dev/null ||
  fail "reason=sessions_threshold_refused"

# 3. Seuil non atteint : l'item est refusé, rien n'est marqué.
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "Bruit isolé", target: "ticket",
  repo: "kube-ops", frictions: ["F-301"], occurrences: 2, sessions: 1}]}' >"$tmp/threshold.json"
run_guard "$tmp/threshold.json" "$tmp/vide.json"
expect_rc 1
expect_finding seuil-non-atteint
expect_nothing_written

# 4. Doublons : la même friction dans deux items, ou deux fois dans le même item.
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "Doublon A", target: "ticket", repo: "kube-ops", frictions: ["F-401"], occurrences: 4, sessions: 3}, {title: "Doublon B", target: "ticket", repo: "agent-harness", frictions: ["F-401"], occurrences: 4, sessions: 3}]}' >"$tmp/dupes.json"
run_guard "$tmp/dupes.json" "$tmp/vide.json"
expect_rc 1
expect_finding friction-en-double
expect_nothing_written
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "Doublon interne", target: "ticket",
  repo: "kube-ops", frictions: ["F-402", "F-402"], occurrences: 5, sessions: 5}]}' >"$tmp/dupe-item.json"
run_guard "$tmp/dupe-item.json" "$tmp/vide.json"
expect_rc 1
expect_finding friction-en-double

# 5. Friction déjà traitée : jamais un second ticket, même avec un item valable à côté.
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "Second ticket pour F-7", target: "ticket", repo: "kube-ops", frictions: ["F-7", "F-501"], occurrences: 9, sessions: 9}, {title: "Item valable", target: "pr", repo: "website", frictions: ["F-502"], occurrences: 3, sessions: 3}]}' >"$tmp/treated-hit.json"
run_guard "$tmp/treated-hit.json" "$tmp/treated.json"
expect_rc 1
expect_finding friction-deja-traitee
expect_nothing_written
jq -e '.counts.valid == 1' "$tmp/out.json" >/dev/null || fail "reason=valid_item_not_counted"

# 6. Plafond par passage : un quatrième item est refusé, trois passent, l'option règle le plafond.
items='[1, 2, 3, 4] | map({title: ("Item " + tostring), target: "ticket", repo: "kube-ops", frictions: [("F-60" + tostring)], occurrences: 3, sessions: 3})'
jq -n --argjson four "$(jq -n "$items")" '{week: "2026-W04", tokensUsed: 2000, items: $four}' >"$tmp/four.json"
run_guard "$tmp/four.json" "$tmp/vide.json"
expect_rc 1
expect_finding trop-de-tickets
expect_nothing_written
items='[1, 2, 3] | map({title: ("Item " + tostring), target: "ticket", repo: "kube-ops", frictions: [("F-70" + tostring)], occurrences: 3, sessions: 3})'
jq -n --argjson three "$(jq -n "$items")" '{week: "2026-W02", tokensUsed: 2000, items: $three}' >"$tmp/three.json"
run_guard "$tmp/three.json" "$tmp/vide.json"
expect_rc 0
jq -e '.counts.accepted == 3 and .markTreated == ["F-701", "F-702", "F-703"]' "$tmp/out.json" >/dev/null ||
  fail "reason=three_items_refused"
run_guard "$tmp/three.json" "$tmp/vide.json" --max-items 2
expect_rc 1
expect_finding trop-de-tickets

# 7. Titre, cible, identifiants et compteurs doivent être exploitables.
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "  ", target: "issue", repo: "kube-ops", frictions: ["F-801", ""], occurrences: "3", sessions: null}]}' >"$tmp/shape.json"
run_guard "$tmp/shape.json" "$tmp/vide.json"
expect_rc 1
for code in titre-absent cible-inconnue friction-sans-identifiant compteurs-invalides; do
  expect_finding "$code"
done
expect_nothing_written
jq -n '{week: "2026-W02", tokensUsed: 1000, items: ["pas un objet"]}' >"$tmp/not-object-item.json"
run_guard "$tmp/not-object-item.json" "$tmp/vide.json"
expect_rc 1
expect_finding entree-invalide
jq -n '{week: "2026-W02", tokensUsed: 1000, items: [{title: "Sans friction", target: "ticket", repo: "kube-ops", frictions: [], occurrences: 9, sessions: 9}]}' >"$tmp/no-friction.json"
run_guard "$tmp/no-friction.json" "$tmp/vide.json"
expect_rc 1
expect_finding friction-sans-identifiant

# 8. Budget et coût du passage : noté, et sous le plafond.
jq -n '{week: "2026-W02", tokensUsed: 300001, items: [{title: "Trop cher", target: "ticket", repo: "kube-ops", frictions: ["F-901"], occurrences: 3, sessions: 3}]}' >"$tmp/over.json"
run_guard "$tmp/over.json" "$tmp/vide.json"
expect_rc 1
expect_finding jetons-depasses
run_guard "$tmp/over.json" "$tmp/vide.json" --budget-tokens 400000
expect_rc 0
jq -n '{week: "2026-W02", items: [{title: "Coût non noté", target: "ticket", repo: "kube-ops", frictions: ["F-902"], occurrences: 3, sessions: 3}]}' >"$tmp/no-cost.json"
run_guard "$tmp/no-cost.json" "$tmp/vide.json"
expect_rc 1
expect_finding jetons-absents
jq -n '{tokensUsed: 1000, items: []}' >"$tmp/no-week.json"
run_guard "$tmp/no-week.json" "$tmp/vide.json"
expect_rc 1
expect_finding semaine-absente

# Un passage sans rien au-dessus du seuil est valide : rien à écrire, rien à marquer.
jq -n '{week: "2026-W02", tokensUsed: 900, items: []}' >"$tmp/empty.json"
run_guard "$tmp/empty.json" "$tmp/vide.json"
expect_rc 0
expect_nothing_written

# 9. Entrées illisibles : jamais rendues comme un passage vide ou propre.
jq -n '{week: "2026-W02", tokensUsed: 1}' >"$tmp/no-items.json"
printf '{' >"$tmp/broken.json"
printf '[{"week": "2026-W02"}]' >"$tmp/not-object.json"
for bad in broken no-items not-object; do
  run_guard "$tmp/$bad.json" "$tmp/vide.json"
  expect_rc 2
done
# Registre absent ou illisible : le passage s'arrête, sinon un doublon serait publié.
run_guard "$tmp/clean.json" "$tmp/absent.json"
expect_rc 2
printf '{"registre": []}\n' >"$tmp/treated-bad.json"
run_guard "$tmp/clean.json" "$tmp/treated-bad.json"
expect_rc 2
printf '{"treated": [7, 8]}\n' >"$tmp/treated-ids.json"
run_guard "$tmp/clean.json" "$tmp/treated-ids.json"
expect_rc 2

echo "OPTIO_HARNESS_TRIAGE_GUARD=PASS"
