#!/usr/bin/env bash
# PLT-555 : le lanceur scripts/run-checks-parallel.mjs decide du resultat de la
# porte locale du depot (`just check` = `npm run check:local`). Aucun test ne le
# couvrait : une regression du lanceur (code de sortie, liste des sous-checks,
# ordre de restitution) passerait la porte verte sans que personne ne le voie.
#
# Ce test rejoue le lanceur dans un bac a sable : une copie du lanceur (donc la
# racine du depot est le dossier temporaire), un faux package.json pour les
# sous-checks npm et une liste bash de fixtures. Aucun reseau, aucune ecriture
# dans le depot, aucun port fixe.
#
# PLT-869 : la porte doit tourner dans un pod (limite CPU, limite memoire, temps a tenir) et
# rendre compte de TOUS les controles et de leur duree : les cas verifies ici portent sur les
# bornes du pod et sur l'etat et la duree rendus pour chaque controle planifie.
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
#   - un sous-check qui depasse son temps maximum est arrete (TIMEOUT), un sous-check
#     tue par un signal (OOM du pod) est compte KILLED, et le budget global epuise
#     compte les controles non demarres (NOT_RUN) : la porte reste rouge ;
#   - un controle arrete ne laisse pas de processus orphelin, un signal arrete la porte (code 143) ;
#   - la concurrence suit la borne CPU du cgroup, puis la place memoire libre du pod ;
#     CHECK_JOBS l'impose quand il est present ;
#   - chaque controle planifie est rendu une fois, avec son etat et sa duree, et le
#     dossier temporaire des journaux est supprime apres la porte.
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
# Controle bloque : il doit etre arrete par le temps maximum du lanceur. Le marqueur
# n'apparait que s'il survit : le groupe de processus doit etre tue avec lui.
cat >"$tmp/tests/hang.sh" <<'SH'
#!/usr/bin/env bash
echo "MARK hang"
sleep 3
touch "${ORPHAN_MARKER:-/dev/null}"
SH
# Controle tue par un signal : le pod l'a arrete (OOM), ce n'est pas un echec ordinaire.
cat >"$tmp/tests/suicide.sh" <<'SH'
#!/usr/bin/env bash
echo "MARK suicide"
kill -9 $$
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
cat >"$tmp/checks-hang.list" <<'LIST'
tests/hang.sh
tests/one-ok.sh
LIST
cat >"$tmp/checks-suicide.list" <<'LIST'
tests/suicide.sh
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
run_launcher env SKIP_CHECKS=tests/two-ok.sh node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list
expect_rc 0
grep -qx 'SKIPPED (perimetre non touche): tests/two-ok.sh' "$RUN_OUT" ||
  fail "reason=skip_not_reported"
expect_groups "tests/one-ok.sh"
if grep -q 'MARK two-ok' "$RUN_OUT"; then fail "reason=skipped_check_still_ran"; fi

# --- SKIP_CHECKS saute le bon element (sous-check npm) ----------------------------
run_launcher env SKIP_CHECKS=sub-ok node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list sub-ok
expect_rc 0
grep -qx 'SKIPPED (perimetre non touche): sub-ok' "$RUN_OUT" ||
  fail "reason=skip_not_reported"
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
# `npm` est absent du PATH : le lanceur ne peut pas demarrer le sous-check npm, qui
# est compte ERROR : la porte reste rouge.
mkdir -p "$tmp/nonpm"
ln -sf "$(command -v node)" "$tmp/nonpm/node"
ln -sf "$(command -v bash)" "$tmp/nonpm/bash"
run_launcher env "PATH=$tmp/nonpm" "$tmp/nonpm/node" "$tmp/scripts/run-checks-parallel.mjs" sub-ok
expect_rc 1
grep -q '^  ERROR .*sub-ok$' "$RUN_OUT" || fail "reason=unrunnable_check_not_reported"

# --- un controle qui depasse son temps maximum est arrete et compte TIMEOUT ---------
# Le controle dort 3 s : le temps maximum (1 s) doit l'arreter et le compter TIMEOUT.
run_launcher env ORPHAN_MARKER="$tmp/orphan.marker" CHECK_TIMEOUT_SECONDS=1 node \
  "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks-hang.list
expect_rc 1
grep -q '^::group::tests/hang.sh ([0-9.]*s, rc=timeout)$' "$RUN_OUT" || fail "reason=timeout_not_reported"
grep -q '^  TIMEOUT .*tests/hang\.sh$' "$RUN_OUT" || fail "reason=timeout_not_in_resume"
grep -q 'timeout=1 killed=' "$RUN_OUT" || fail "reason=timeout_not_counted"
grep -q 'echecs=1/2' "$RUN_OUT" || fail "reason=unexpected_failure_count"
sleep 4
[[ ! -e "$tmp/orphan.marker" ]] || fail "reason=orphan_process_survived"

# --- un controle tue par un signal compte KILLED ------------------------------------
# Le controle se tue lui-meme (SIGKILL) : le pod l'a arrete, ce n'est pas un echec ordinaire.
run_launcher node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks-suicide.list
expect_rc 1
grep -q '^::group::tests/suicide.sh ([0-9.]*s, rc=signal:SIGKILL)$' "$RUN_OUT" || fail "reason=signal_not_reported"
grep -q '^  KILLED .*tests/suicide\.sh$' "$RUN_OUT" || fail "reason=signal_not_in_resume"
grep -q 'killed=1 error=' "$RUN_OUT" || fail "reason=signal_not_counted"

# --- le budget global epuise compte les controles non demarres (NOT_RUN) ------------
# Une seule concurrence, un budget global de 2 s : le premier controle est arrete par le
# budget, le second n'est jamais demarre mais doit etre rendu.
run_launcher env CHECK_JOBS=1 CHECK_DEADLINE_SECONDS=2 node \
  "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks-hang.list
expect_rc 1
grep -q '^  NOTRUN .*tests/one-ok\.sh$' "$RUN_OUT" || fail "reason=not_run_not_in_resume"
grep -q 'not_run=1 not_accounted=' "$RUN_OUT" || fail "reason=not_run_not_counted"
grep -q '^::group::tests/one-ok.sh ([0-9.]*s, rc=not_run)$' "$RUN_OUT" || fail "reason=not_run_not_reported"

# --- un signal arrete la porte : code 143 et journaux effaces ----------------------------
# La fin de tache du pod envoie SIGTERM : le lanceur doit rendre la main et effacer les journaux.
mkdir -p "$tmp/tmpwork2"
TMPDIR="$tmp/tmpwork2" node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks-hang.list >/dev/null 2>&1 &
launcher_pid=$!
sleep 2
kill -TERM "$launcher_pid" 2>/dev/null || fail "reason=signal_not_delivered"
sig_rc=0
wait "$launcher_pid" || sig_rc=$?
[[ "$sig_rc" -eq 143 ]] || fail "reason=unexpected_signal_rc want=143 got=$sig_rc"
[[ -z "$(ls -A "$tmp/tmpwork2")" ]] || fail "reason=temp_dir_not_removed_on_signal"

# --- la concurrence suit la borne CPU du pod ----------------------------------------
# cgroup de fixture : 1 CPU, memoire large. La concurrence doit etre 1.
mkdir -p "$tmp/cgroup-cpu"
printf '100000 100000\n' >"$tmp/cgroup-cpu/cpu.max"
printf '4294967296\n' >"$tmp/cgroup-cpu/memory.max"
printf '0\n' >"$tmp/cgroup-cpu/memory.current"
run_launcher env CHECK_CGROUP_ROOT="$tmp/cgroup-cpu" node \
  "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list
expect_rc 0
grep -q '^CHECK_BUDGET .*jobs=1 source=pod' "$RUN_OUT" || fail "reason=cpu_quota_not_bound"

# --- la concurrence suit la place memoire libre du pod ------------------------------
# cgroup de fixture : aucun quota CPU, mais 300 Mio de memoire pour 512 Mio par
# controle : la porte doit se limiter a un controle a la fois.
mkdir -p "$tmp/cgroup-mem"
printf 'max 100000\n' >"$tmp/cgroup-mem/cpu.max"
printf '314572800\n' >"$tmp/cgroup-mem/memory.max"
printf '0\n' >"$tmp/cgroup-mem/memory.current"
run_launcher env CHECK_CGROUP_ROOT="$tmp/cgroup-mem" node \
  "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list
expect_rc 0
grep -q '^CHECK_BUDGET .*jobs=1 source=pod' "$RUN_OUT" || fail "reason=memory_not_bound"

# --- CHECK_JOBS impose la concurrence -----------------------------------------------
run_launcher env CHECK_CGROUP_ROOT="$tmp/cgroup-cpu" CHECK_JOBS=2 node \
  "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list
expect_rc 0
grep -q '^CHECK_BUDGET .*jobs=2 source=CHECK_JOBS' "$RUN_OUT" || fail "reason=check_jobs_not_honored"

# --- chaque controle planifie est rendu avec son etat et sa duree ---------------------
run_launcher node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks-fail.list sub-ok
expect_rc 1
grep -q '^COMPTES controls=4 ok=3 fail=1 timeout=0 killed=0 error=0 not_run=0 not_accounted=0 skipped=0$' "$RUN_OUT" ||
  fail "reason=counts_not_exhaustive"

# --- le dossier temporaire des journaux est supprime ----------------------------------
mkdir -p "$tmp/tmpwork"
run_launcher env TMPDIR="$tmp/tmpwork" node "$tmp/scripts/run-checks-parallel.mjs" --bash-list checks.list
expect_rc 0
[[ -z "$(ls -A "$tmp/tmpwork")" ]] || fail "reason=temp_dir_not_removed content=$(ls -A "$tmp/tmpwork")"

if command -v shellcheck >/dev/null; then
  shellcheck -s bash "$test_file" || fail "reason=shellcheck_failed"
fi

echo "RUN_CHECKS_PARALLEL=PASS cases=19"
