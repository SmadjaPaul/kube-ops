#!/usr/bin/env bash
# PLT-555 : le lanceur scripts/run-checks-parallel.mjs decide du resultat de la
# porte locale du depot (`mise run check` = `npm run check:local`). Aucun test ne le
# couvrait : une regression du lanceur (code de sortie, liste des sous-checks,
# ordre de restitution) passerait la porte verte sans que personne ne le voie.
#
# Ce test rejoue le lanceur dans un bac a sable : une copie du lanceur (donc la
# racine du depot est le dossier temporaire), un faux package.json pour les
# sous-checks npm et une liste bash de fixtures. Aucun reseau, aucune ecriture
# dans le depot, aucun port fixe.
#
# Cas couverts :
#   - un echec parmi des succes rend le code 1, le resume compte l'echec et le
#     code de retour du sous-check est restitue ;
#   - l'echec d'un sous-check npm rend lui aussi le code 1 ;
#   - des sous-checks qui reussissent rendent le code 0 ;
#   - SKIP_CHECKS saute le bon element (liste bash ou sous-check npm) sans
#     l'executer, et le reste de la porte passe ;
#   - une porte ou tout est saute rend le code 1 (une porte vide n'est pas verte) ;
#   - la liste bash ignore les commentaires et les lignes vides ;
#   - la sortie garde l'ordre d'origine des sous-checks, meme quand un
#     sous-check lent se termine apres les autres (le resume, lui, est trie par
#     duree decroissante) ;
#   - un sous-check qui ne peut pas demarrer ne rend jamais la porte verte ;
#   - compteur et durees par cas sont lus et publies (bilan, manifeste JSON, GATE_MANIFEST) ;
#     un compteur incoherent fait rester la porte rouge ;
#   - une sortie longue lue lentement par un tube arrive entiere, resume et manifeste compris, et le
#     code de retour reste celui des sous-checks ;
#   - l'union des parts de la CI est la liste entiere, sans doublon ; une part invalide ou vide est rouge ;
#   - le check requis `v1-contract` attend tous les jobs et refuse tout resultat autre que success.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
launcher="$repo_root/scripts/run-checks-parallel.mjs"
test_file="$repo_root/tests/harness/run-checks-parallel-test.sh"
bash_list="$repo_root/scripts/check-bash-tests.list"

fail() {
  echo "RUN_CHECKS_PARALLEL=FAIL $*" >&2
  exit 1
}

command -v node >/dev/null || { echo "RUN_CHECKS_PARALLEL=BLOCKED reason=node_required"; exit 2; }
command -v npm >/dev/null || { echo "RUN_CHECKS_PARALLEL=BLOCKED reason=npm_required"; exit 2; }

[[ -f "$launcher" ]] || fail "reason=missing_launcher path=$launcher"

# Le test doit tourner dans la porte locale canonique.
grep -qx 'tests/harness/run-checks-parallel-test.sh' "$bash_list" ||
  fail "reason=not_listed file=scripts/check-bash-tests.list"

# Le lanceur couvert est bien celui que la porte locale du depot execute.
grep -q '"check:local": "node scripts/run-checks-parallel.mjs' "$repo_root/package.json" ||
  fail "reason=launcher_not_used_by_check_local file=package.json"
grep -q -- '--bash-list scripts/check-bash-tests.list' "$repo_root/package.json" ||
  fail "reason=bash_list_not_used_by_check_local file=package.json"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/run-checks-parallel-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# --- bac a sable -----------------------------------------------------------------
# Le lanceur calcule sa racine depuis l'emplacement du fichier : copie a l'identique
# dans $tmp/scripts, la racine du bac a sable est donc $tmp.
mkdir -p "$tmp/scripts" "$tmp/tests"
cp "$launcher" "$tmp/scripts/run-checks-parallel.mjs"
cmp -s "$launcher" "$tmp/scripts/run-checks-parallel.mjs" || fail "reason=copy_differs"

cat >"$tmp/package.json" <<'JSON'
{
  "name": "run-checks-parallel-fixture",
  "version": "0.0.0",
  "private": true,
  "scripts": {
    "sub-ok": "echo MARK sub-ok",
    "sub-fail": "echo MARK sub-fail; exit 3"
  }
}
JSON

cat >"$tmp/tests/one-ok.sh" <<'SH'
#!/usr/bin/env bash
echo "MARK one-ok"
SH
cat >"$tmp/tests/two-ok.sh" <<'SH'
#!/usr/bin/env bash
echo "MARK two-ok"
SH
cat >"$tmp/tests/boom.sh" <<'SH'
#!/usr/bin/env bash
echo "MARK boom"
exit 7
SH
cat >"$tmp/tests/slow-ok.sh" <<'SH'
#!/usr/bin/env bash
echo "MARK slow-ok"
sleep 2
SH

# Listes bash : les commentaires et les lignes vides sont ignores, l'ordre des
# lignes utiles est l'ordre d'origine de la sortie attendue.
cat >"$tmp/checks.list" <<'LIST'
# un commentaire de tete

tests/one-ok.sh
   # un commentaire indente
tests/two-ok.sh
LIST
cat >"$tmp/checks-fail.list" <<'LIST'
# un echec au milieu de succes
tests/one-ok.sh
tests/boom.sh
tests/two-ok.sh
LIST
cat >"$tmp/checks-order.list" <<'LIST'
tests/slow-ok.sh
tests/one-ok.sh
tests/two-ok.sh
LIST

# Tests instrumentes : un compteur de cas explicite (GATE_CASES), la convention
# historique « NOM=PASS cases=N » (qui compte des assertions) et des durees par cas.
cat >"$tmp/tests/cases-ok.sh" <<'SH'
#!/usr/bin/env bash
echo "GATE_CASE alpha 120"
echo "GATE_CASE beta 340"
echo "GATE_CASES=2"
SH
cat >"$tmp/tests/legacy-ok.sh" <<'SH'
#!/usr/bin/env bash
echo "LEGACY=PASS cases=3"
SH
cat >"$tmp/tests/cases-fail.sh" <<'SH'
#!/usr/bin/env bash
echo "GATE_CASE slow 4200"
echo "GATE_CASES=1"
exit 3
SH
cat >"$tmp/tests/cases-inconsistent.sh" <<'SH'
#!/usr/bin/env bash
echo "GATE_CASES=9"
echo "GATE_CASE only 10"
SH
cat >"$tmp/tests/cases-no-timings.sh" <<'SH'
#!/usr/bin/env bash
echo "GATE_CASES=3"
SH
echo 'echo "GATE_CASE orphelin 10"' >"$tmp/tests/cases-uncounted.sh"
printf 'echo "GATE_CASES=1"\necho "GATE_CASE tardif 10"\n' >"$tmp/tests/cases-late.sh"
cat >"$tmp/tests/cases-multi.sh" <<'SH'
for cas in a b; do bash -c 'source "$1"; gate_case_begin "$2"; gate_case_end; gate_cases; gate_case_begin "$2 bis"; gate_case_end; gate_cases' bash "$GATE_LIB" "$cas"; done
SH
printf 'tests/cases-ok.sh\ntests/cases-multi.sh\n' >"$tmp/checks-multi.list"
cat >"$tmp/checks-cases.list" <<'LIST'
tests/cases-ok.sh
tests/legacy-ok.sh
LIST
cat >"$tmp/checks-cases-fail.list" <<'LIST'
tests/cases-ok.sh
tests/cases-fail.sh
LIST
cat >"$tmp/checks-cases-inconsistent.list" <<'LIST'
tests/cases-inconsistent.sh
tests/cases-no-timings.sh
tests/cases-uncounted.sh
tests/cases-late.sh
LIST

# --- helpers ---------------------------------------------------------------------
RUN_OUT="$tmp/run.out"
RUN_ERR="$tmp/run.err"
RUN_RC=0

run_launcher() { # <args...> : lance le lanceur, stdout et stderr sont captures
  RUN_RC=0
  "$@" >"$RUN_OUT" 2>"$RUN_ERR" || RUN_RC=$?
}

group_names() { sed -n 's/^::group::\([^ ]*\) .*/\1/p' "$RUN_OUT"; }

expect_rc() { # <attendu>
  [[ "$RUN_RC" -eq "$1" ]] ||
    fail "reason=unexpected_rc want=$1 got=$RUN_RC stderr=$(tr '\n' ' ' <"$RUN_ERR")"
}

expect_groups() { # <liste de noms, un par ligne>
  local actual
  actual="$(group_names)"
  [[ "$actual" == "$1" ]] ||
    fail "reason=unexpected_groups want=$(printf '%s' "$1" | tr '\n' ' ') got=$(printf '%s' "$actual" | tr '\n' ' ')"
}

# --- un echec parmi des succes rend le code 1 ------------------------------------
run_launcher node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks-fail.list sub-ok
expect_rc 1
expect_groups "tests/one-ok.sh
tests/boom.sh
tests/two-ok.sh
sub-ok"
grep -q '^::group::tests/boom.sh ([0-9.]*s, rc=7)$' "$RUN_OUT" || fail "reason=missing_failure_code"
grep -q '^::group::tests/one-ok.sh ([0-9.]*s, rc=0)$' "$RUN_OUT" || fail "reason=unexpected_success_code"
grep -q '^  FAIL .*tests/boom\.sh$' "$RUN_OUT" || fail "reason=failure_not_in_resume"
grep -q 'echecs=1/4' "$RUN_OUT" || fail "reason=unexpected_failure_count"

# --- l'echec d'un sous-check npm rend aussi le code 1 -----------------------------
run_launcher node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list sub-fail
expect_rc 1
grep -q '^::group::sub-fail ([0-9.]*s, rc=3)$' "$RUN_OUT" || fail "reason=missing_failure_code"
grep -q 'echecs=1/3' "$RUN_OUT" || fail "reason=unexpected_failure_count"

# --- des sous-checks qui reussissent rendent le code 0 -----------------------------
run_launcher node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list
expect_rc 0
expect_groups "tests/one-ok.sh
tests/two-ok.sh"
grep -q 'echecs=0/2' "$RUN_OUT" || fail "reason=unexpected_failure_count"

# --- SKIP_CHECKS saute le bon element (liste bash) --------------------------------
sed "s,^tests,./tests," "$tmp/checks.list" >"$tmp/alias.list"
run_launcher node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list --bash-list alias.list
expect_rc 1
grep -q 'sous-check en double : tests/one-ok.sh' "$RUN_ERR" || fail "reason=duplicate_accepted"

run_launcher env SKIP_CHECKS=tests/two-ok.sh node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list
expect_rc 0
grep -qx 'SKIPPED (perimetre non touche): tests/two-ok.sh' "$RUN_OUT" ||
  fail "reason=skip_not_reported"
expect_groups "tests/one-ok.sh"
if grep -q 'MARK two-ok' "$RUN_OUT"; then fail "reason=skipped_check_still_ran"; fi

# --- SKIP_CHECKS saute le bon element (sous-check npm) ----------------------------
run_launcher env SKIP_CHECKS=sub-ok node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list sub-ok
expect_rc 0
grep -qx 'SKIPPED (perimetre non touche): sub-ok' "$RUN_OUT" || fail "reason=skip_not_reported"
expect_groups "tests/one-ok.sh
tests/two-ok.sh"

# --- une porte ou tout est saute n'est pas verte ----------------------------------
run_launcher env SKIP_CHECKS=tests/one-ok.sh,tests/two-ok.sh node \
  "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list
expect_rc 1
grep -q 'aucun sous-check a executer' "$RUN_ERR" || fail "reason=empty_gate_not_reported"

# --- la liste bash ignore les commentaires et les lignes vides ----------------------
# La liste contient deux commentaires (l'un indente) et une ligne vide : seuls les
# deux scripts reels doivent apparaitre, dans l'ordre de la liste.
run_launcher node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list
expect_rc 0
expect_groups "tests/one-ok.sh
tests/two-ok.sh"
groups=$(group_names) || fail "reason=group_read_failed"
while IFS= read -r group_name; do
  [[ "$group_name" == \#* ]] && fail "reason=comment_ran_as_a_check"
done <<<"$groups"

# --- la sortie garde l'ordre d'origine ---------------------------------------------
# Le sous-check lent est le premier de la liste : il se termine apres les autres
# (concurrence), mais il doit rester le premier groupe restitue.
run_launcher node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks-order.list
expect_rc 0
expect_groups "tests/slow-ok.sh
tests/one-ok.sh
tests/two-ok.sh"
resume_first="$(grep -E '^  (OK|FAIL) ' "$RUN_OUT" | head -1)"
[[ "$resume_first" == *'tests/slow-ok.sh' ]] ||
  fail "reason=resume_not_sorted_by_duration first=$resume_first"

# --- un sous-check qui ne peut pas demarrer ne rend jamais la porte verte ------------
# `npm` est absent du PATH : le lanceur ne peut pas demarrer le sous-check npm.
# La porte doit rester rouge (le lanceur plante sur une erreur de spawn non
# geree : le code est bien different de 0, c'est ce qui compte ici).
mkdir -p "$tmp/nonpm"
ln -sf "$(command -v node)" "$tmp/nonpm/node"
ln -sf "$(command -v bash)" "$tmp/nonpm/bash"
run_launcher env "PATH=$tmp/nonpm" "$tmp/nonpm/node" "$tmp/scripts/run-checks-parallel.mjs" sub-ok
[[ "$RUN_RC" -ne 0 ]] || fail "reason=green_gate_with_unrunnable_check"

# --- l'instrumentation des cas est comptee et publiee --------------------------------
# Le compteur de cas mesures (GATE_CASES=2) est compte ; la convention historique
# (cases=3) compte des assertions : elle est publiee a part, jamais comparee aux durees.
run_launcher node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks-cases.list
expect_rc 0
grep -q 'GATE_BILAN ' "$RUN_OUT" || fail "reason=bilan_not_reported"
grep -qE '(^| )checks=2( |$)' "$RUN_OUT" || fail "reason=check_count_not_reported"
grep -qE '(^| )cases=2( |$)' "$RUN_OUT" || fail "reason=case_count_not_reported"
grep -qE '(^| )cases_legacy=3( |$)' "$RUN_OUT" || fail "reason=legacy_counter_not_reported"
grep -qE '(^| )cases_reported=1( |$)' "$RUN_OUT" || fail "reason=case_counter_not_reported"
grep -qE '(^| )cases_unknown=1( |$)' "$RUN_OUT" || fail "reason=unknown_cases_not_reported"
grep -qE '(^| )case_timings=2( |$)' "$RUN_OUT" || fail "reason=case_timings_not_reported"

# --- le manifeste est produit et ecrit sur demande ----------------------------------
manifest="$tmp/manifest.json"
run_launcher env GATE_MANIFEST="$manifest" node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks-cases.list
expect_rc 0
[[ -f "$manifest" ]] || fail "reason=manifest_not_written"
grep -q '^::group::GATE_MANIFEST$' "$RUN_OUT" || fail "reason=manifest_not_printed"
node -e '
const fs = require("fs");
const m = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
const want = (got, expected, what) => { if (JSON.stringify(got) !== JSON.stringify(expected)) throw new Error(what + ": " + JSON.stringify(got)); };
want(m.schema, "kube-ops/gate-manifest/v1", "schema");
want(m.totals, { checks: 2, ok: 2, failed: 0, cases: 2, cases_legacy: 3, cases_reported: 1, cases_unknown: 1, case_timings: 2, cases_inconsistent: 0 }, "totals");
if (!(m.wall_ms > 0)) throw new Error("wall_ms: " + m.wall_ms);
// La somme sequentielle vaut au moins le sous-check le plus lent (les autres
// tournent en parallele : la somme peut rester sous la duree mur).
const slowest = Math.max(...m.checks.map((c) => c.duration_ms));
if (!(m.sequential_ms >= slowest)) throw new Error("sequential_ms: " + m.sequential_ms);
const first = m.checks.find((c) => c.name === "tests/cases-ok.sh");
if (!first) throw new Error("missing check tests/cases-ok.sh");
want(first.kind, "bash", "kind");
want(first.rc, 0, "rc");
want(first.cases, 2, "cases");
want(first.cases_reported, true, "cases_reported");
if (!(first.duration_ms >= 0)) throw new Error("duration_ms: " + first.duration_ms);
want(first.case_timings.map((t) => t.name), ["alpha", "beta"], "case timing names");
want(first.case_timings.map((t) => t.duration_ms), [120, 340], "case timing durations");
const legacy = m.checks.find((c) => c.name === "tests/legacy-ok.sh");
if (!legacy) throw new Error("missing check tests/legacy-ok.sh");
want(legacy.cases, null, "legacy cases");
want(legacy.cases_legacy, 3, "legacy counter");
want(legacy.case_timings.length, 0, "legacy case timings");
want(legacy.cases_consistent, true, "legacy cases_consistent");
' "$manifest" || fail "reason=invalid_manifest"

# --- helper reel, gate_cases appele deux fois par processus : aucun cas compte deux fois -
run_launcher env GATE_LIB="$repo_root/scripts/lib/gate-instrument.sh" node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks-multi.list
expect_rc 0
# 6 cas = 2 (cases-ok.sh : alpha, beta) + 4 (cases-multi.sh).
grep -qE ' cases=6 .* cases_reported=2 .* case_timings=6 cases_inconsistent=0$' "$RUN_OUT" || fail "reason=global_case_total_wrong"

# --- un sous-check en echec reste dans le manifeste ----------------------------------
run_launcher env GATE_MANIFEST="$tmp/manifest-fail.json" node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks-cases-fail.list
expect_rc 1
[[ -f "$tmp/manifest-fail.json" ]] || fail "reason=manifest_not_written_on_failure"
node -e '
const fs = require("fs");
const m = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
if (m.totals.failed !== 1) throw new Error("totals.failed: " + m.totals.failed);
const failed = m.checks.find((c) => c.name === "tests/cases-fail.sh");
if (!failed) throw new Error("missing failed check");
if (failed.rc !== 3) throw new Error("rc: " + failed.rc);
if (failed.cases !== 1) throw new Error("cases: " + failed.cases);
' "$tmp/manifest-fail.json" || fail "reason=invalid_manifest_on_failure"

# --- un compteur de cas incoherent avec les durees refuse la porte ------------------
# Compteur sans duree, duree sans compteur ou nombres differents : porte rouge, cas hors total.
run_launcher env GATE_MANIFEST="$tmp/manifest-inconsistent.json" node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks-cases-inconsistent.list
expect_rc 1
grep -q 'GATE_CASES_INCONSISTENT' "$RUN_OUT" || fail "reason=inconsistent_counter_not_reported"
node -e 'const m = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
if (m.totals.cases_inconsistent !== 4 || m.totals.cases !== 0 || m.checks[0].cases_consistent !== false) throw new Error("incoherence: " + JSON.stringify(m.totals));' "$tmp/manifest-inconsistent.json" || fail "reason=invalid_manifest_on_inconsistent"

# --- parts (CHECK_SHARD) : la vraie liste de `npm run check`, avec des sous-checks factices ---
real="$tmp/real"
mkdir -p "$real/scripts"
cp "$launcher" "$real/scripts/"
cp "$repo_root/scripts/check-bash-tests-ci.list" "$real/scripts/"
node -e '
const [src, dst] = process.argv.slice(1), fs = require("fs");
const { type, scripts } = JSON.parse(fs.readFileSync(src, "utf8"));
for (const name of Object.keys(scripts)) if (name !== "check") scripts[name] = "true";
fs.writeFileSync(dst, JSON.stringify({ type, scripts }));
' "$repo_root/package.json" "$real/package.json"
sed 's/^ *//; /^#/d; /^$/d' "$real/scripts/check-bash-tests-ci.list" | while read -r path; do
  mkdir -p "$real/$(dirname "$path")"
  : >"$real/$path"
done
run_launcher env -u CHECK_SHARD npm --prefix "$real" run check
expect_rc 0
group_names | sort >"$tmp/all"
: >"$tmp/parts"
workflow="$repo_root/.github/workflows/v1-contract.yaml"
while read -r part; do
  run_launcher env CHECK_SHARD="$part" npm --prefix "$real" run check
  expect_rc 0
  group_names >>"$tmp/parts"
done < <(yq -r '.jobs.npm-check.strategy.matrix.part[]' "$workflow")
[[ "$(wc -l <"$tmp/all")" -gt 100 ]] || fail "reason=real_list_too_short"
sort "$tmp/parts" | cmp -s - "$tmp/all" || fail "reason=shards_differ_from_full_list"
for bad in 0/2 3/2 1 a/b 1/2/3; do
  run_launcher env CHECK_SHARD="$bad" node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list
  expect_rc 1
done
run_launcher env CHECK_SHARD=3/3 node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list
expect_rc 1

# Une sortie plus longue que le tampon d'un tube, lue lentement : rien n'est perdu.
printf 'head -c 300000 /dev/zero | tr "\\0" x | fold -w 100\necho\n' >"$tmp/tests/long.sh"
for last in 0 3; do
  printf 'echo MARK dernier\nexit %s\n' "$last" >"$tmp/tests/dernier.sh"
  printf 'tests/long.sh\ntests/dernier.sh\n' >"$tmp/long.list"
  rc=0
  (cd "$tmp" && node scripts/run-checks-parallel.mjs --bash-list long.list) 2>&1 | { sleep 1; cat; } >"$tmp/long.out" || rc=$?
  [[ "$rc" == "$((last > 0))" ]] || fail "reason=long_output_rc got=$rc last=$last"
  grep -qx 'MARK dernier' "$tmp/long.out" || fail "reason=long_output_truncated missing=last_check"
  grep -q '^total wall ' "$tmp/long.out" || fail "reason=long_output_truncated missing=summary"
  [[ "$(tail -n 1 "$tmp/long.out")" == '::endgroup::' ]] || fail "reason=long_output_truncated missing=manifest_end"
done

# Un manifeste demande mais impossible a ecrire rend la porte rouge, meme si tout passe.
printf 'tests/dernier.sh\n' >"$tmp/long.list"
printf 'true\n' >"$tmp/tests/dernier.sh"
run_launcher env GATE_MANIFEST="$tmp/package.json/manifest.json" node "$tmp/scripts/run-checks-parallel.mjs" --bash-list long.list
expect_rc 1

# Le check requis `v1-contract` attend tous les autres jobs et refuse tout resultat autre que success.
[[ "$(yq -r '.jobs.validate.name, .jobs.validate["if"]' "$workflow")" == $'v1-contract\nalways()' ]] || fail "reason=final_job_conditional"
[[ "$(yq -r '.jobs.validate.needs[]' "$workflow" | sort)" == "$(yq -r '.jobs | keys | .[] | select(. != "validate")' "$workflow" | sort)" ]] ||
  fail "reason=final_job_does_not_wait_for_every_job"
[[ "$(yq '[.jobs[] | select(has("continue-on-error") or (.steps[] | has("continue-on-error")))] | length' <(yq 'explode(.)' "$workflow"))" == 0 ]] ||
  fail "reason=continue_on_error"
final="$(yq -r '.jobs.validate.steps[0].run' "$workflow")"
for a in success failure cancelled skipped ''; do
  for b in success failure cancelled skipped ''; do
    run_launcher env NPM_CHECK="$a" CONTRATS="$b" bash -e -c "$final"
    if [[ "$a$b" == successsuccess ]]; then expect_rc 0; else expect_rc 1; fi
  done
done

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$test_file" || fail "reason=shellcheck_failed"
fi

echo "RUN_CHECKS_PARALLEL=PASS cases=23"
