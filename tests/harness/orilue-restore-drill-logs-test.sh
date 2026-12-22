#!/usr/bin/env bash
# PLT-1018 : la cible préparée k8s/optional/orilue-restore-drill reste inerte, et une restauration
# en échec ne recopie le mot de passe du USER MAPPING ni dans le journal du Job ni dans le journal
# serveur (les deux sont collectés).
#
# Le test joue le vrai script du Job contre un PostgreSQL jetable (socket Unix, aucun port) démarré
# avec les réglages du Cluster rendu. Données et mot de passe fictifs, aucun accès cluster. Deux
# mutations prouvent que chaque protection porte : sans elle, le mot de passe fictif apparaît.
#
# Prérequis : binaires serveur PostgreSQL (PG_BINDIR, sinon pg_config, sinon /usr/lib/postgresql),
# l'extension postgres_fdw, kustomize et yq. Absents = FAIL, jamais un test sauté.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
drill="$repo_root/k8s/optional/orilue-restore-drill"
# Messages du serveur en anglais, et postmaster monothread sur macOS.
export LC_ALL=C
fail() {
  echo "ORILUE_RESTORE_DRILL_LOGS=FAIL $*" >&2
  exit 1
}

bindir="${PG_BINDIR:-}"
if [ -z "$bindir" ] && command -v pg_config >/dev/null 2>&1; then
  bindir="$(pg_config --bindir)"
fi
if [ ! -x "$bindir/initdb" ]; then
  bindir="$(find /usr/lib/postgresql -maxdepth 3 -name initdb 2>/dev/null | sort -V | tail -1)"
  bindir="${bindir%/initdb}"
fi
[ -x "$bindir/initdb" ] || fail "reason=postgresql_server_binaries_missing (PG_BINDIR)"
command -v kustomize >/dev/null 2>&1 || fail "reason=kustomize_missing"
command -v yq >/dev/null 2>&1 || fail "reason=yq_missing"

# --- inerte : rien de suivi par Argo ne nomme le dossier
outside=$(grep -rl "orilue-restore-drill" "$repo_root/k8s" | grep -v "^$drill/" || true)
if [ -n "$outside" ]; then
  fail "reason=drill_referenced_outside_its_directory"
fi

bash "$repo_root/scripts/restore-drill-readonly-contract.sh" "$drill" >/dev/null || fail "reason=readonly_contract"

# /tmp en dur : le chemin d'une socket Unix est limité à ~100 caractères.
work="$(mktemp -d /tmp/ord.XXXXXX)"
# initdb refuse root : sous root, le serveur tourne en `nobody`.
as_pg=()
if [ "$(id -u)" = 0 ]; then
  as_pg=(setpriv --reuid=nobody --regid=nogroup --clear-groups)
  chmod 755 "$work"
fi
cleanup() {
  local data
  for data in "$work"/*/data; do
    [ -d "$data" ] || continue
    "${as_pg[@]+"${as_pg[@]}"}" "$bindir/pg_ctl" -D "$data" -m immediate stop >/dev/null 2>&1 || true
  done
  rm -rf "$work"
}
trap cleanup EXIT

kustomize build "$drill" >"$work/render.yaml"
yq -r 'select(.kind == "Cluster") | .spec.postgresql.parameters | to_entries | .[] | .key + "=" + .value' \
  "$work/render.yaml" >"$work/parameters"
yq -r 'select(.kind == "Job") | .spec.template.spec.containers[0].args[0]' "$work/render.yaml" >"$work/job.sh"
[ -s "$work/parameters" ] && [ -s "$work/job.sh" ] || fail "reason=render_incomplete"

# Tirée à chaque passage : aucune valeur dans le dépôt.
secret="fictif-$$-$RANDOM"

# $1 cas, $2 sabotage (1 : la cible a déjà le mapping, le CREATE USER MAPPING du dump échoue),
# $3 fichier de réglages, $4 script du Job. Laisse out, server.log et rc dans $work/$1.
run_case() {
  local case_dir="$work/$1" sabotage="$2" line opts="" rc=0
  mkdir -p "$case_dir/sock" "$case_dir/data" "$case_dir/shim"
  [ "${#as_pg[@]}" = 0 ] || chown -R nobody:nogroup "$case_dir"
  while IFS= read -r line; do opts="$opts -c $line"; done <"$3"
  (
    cd "$case_dir"
    "${as_pg[@]+"${as_pg[@]}"}" "$bindir/initdb" -D "$case_dir/data" -U postgres -A trust --no-sync >initdb.log
    "${as_pg[@]+"${as_pg[@]}"}" "$bindir/pg_ctl" -D "$case_dir/data" -w -l "$case_dir/data/server.log" \
      -o "-k $case_dir/sock -c listen_addresses= -c fsync=off $opts" start >/dev/null
  )
  sql() { "$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$case_dir/sock" -U postgres "$@"; }
  sql -c 'create role orilue login' -c 'create database orilue owner orilue'
  sql -d orilue >/dev/null <<SQL
create extension postgres_fdw;
grant usage on foreign data wrapper postgres_fdw to orilue;
grant create on schema public to orilue;
set role orilue;
create server miniflux foreign data wrapper postgres_fdw options (host 'base.invalid', dbname 'miniflux');
create user mapping for orilue server miniflux options (user 'lecteur_fictif', password '$secret');
create table articles (id int primary key);
insert into articles values (1), (2), (3);
SQL
  if [ "$sabotage" = 1 ]; then
    cat >"$case_dir/shim/pg_restore" <<SHIM
#!/usr/bin/env bash
"$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$case_dir/sock" -U postgres -d orilue_relu >/dev/null <<SQL
set role orilue;
create server miniflux foreign data wrapper postgres_fdw;
create user mapping for orilue server miniflux;
SQL
exec "$bindir/pg_restore" "\$@"
SHIM
    chmod +x "$case_dir/shim/pg_restore"
  fi
  PATH="$case_dir/shim:$bindir:$PATH" PGHOST="$case_dir/sock" PGUSER=postgres \
    bash -ec "$(cat "$4")" >"$case_dir/out" 2>&1 || rc=$?
  echo "$rc" >"$case_dir/rc"
  "${as_pg[@]+"${as_pg[@]}"}" "$bindir/pg_ctl" -D "$case_dir/data" -m fast stop >/dev/null
}
rc_of() { cat "$work/$1/rc"; }
leaks() { grep -qF "$secret" "$1"; }

# --- cas nominal : la restauration réussit et les comptes sortent
run_case ok 0 "$work/parameters" "$work/job.sh"
{ [ "$(rc_of ok)" = 0 ] && grep -qx "ORILUE_RESTORE=PASS" "$work/ok/out" &&
  grep -qx "public.articles=3" "$work/ok/out"; } || fail "reason=nominal $(tail -1 "$work/ok/out")"

# --- restauration en échec : l'erreur est réelle, aucun des deux journaux ne porte le mot de passe
run_case echec 1 "$work/parameters" "$work/job.sh"
{ [ "$(rc_of echec)" != 0 ] && grep -qx "ORILUE_RESTORE=FAIL reason=pg_restore" "$work/echec/out"; } ||
  fail "reason=failure_case_did_not_fail_on_pg_restore"
grep -qF 'ERROR:  user mapping for "orilue" already exists' "$work/echec/data/server.log" ||
  fail "reason=server_log_without_the_expected_error"
if leaks "$work/echec/out"; then fail "reason=password_in_job_log"; fi
if leaks "$work/echec/data/server.log"; then fail "reason=password_in_server_log"; fi

# --- mutation 1 : sans log_min_error_statement, le journal serveur porte le mot de passe
grep -v '^log_min_error_statement=' "$work/parameters" >"$work/parameters.mutant"
run_case mutation-serveur 1 "$work/parameters.mutant" "$work/job.sh"
leaks "$work/mutation-serveur/data/server.log" || fail "reason=server_mutation_not_detected"

# --- mutation 2 : sortie de pg_restore non jetée, le journal du Job porte le mot de passe
sed '/^pg_restore /s| >/dev/null 2>&1| |' "$work/job.sh" >"$work/job.mutant.sh"
if cmp -s "$work/job.sh" "$work/job.mutant.sh"; then fail "reason=job_mutation_did_not_apply"; fi
run_case mutation-job 1 "$work/parameters" "$work/job.mutant.sh"
leaks "$work/mutation-job/out" || fail "reason=job_mutation_not_detected"

echo "ORILUE_RESTORE_DRILL_LOGS=PASS server=$("$bindir/postgres" --version | awk '{print $3}')"
