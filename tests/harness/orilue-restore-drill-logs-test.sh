#!/usr/bin/env bash
# PLT-1018 : la cible préparée k8s/optional/orilue-restore-drill reste inerte, et une restauration
# en échec ne recopie le mot de passe du USER MAPPING ni dans le journal du Job ni dans le journal
# serveur (les deux sont collectés).
#
# Le test joue le vrai script du Job contre un PostgreSQL jetable (socket Unix, aucun port) démarré
# avec les réglages du Cluster rendu et le journal au format CNPG (collecteur, csvlog). Données et
# mot de passe fictifs, aucun accès cluster. Des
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
{ [ -s "$work/parameters" ] && [ -s "$work/job.sh" ]; } || fail "reason=render_incomplete"
# longhorn-fast est en Retain : la copie survivrait au retrait du drill.
[ "$(yq -r 'select(.kind == "Cluster") | .spec.storage.storageClass' "$work/render.yaml")" = longhorn-drill ] ||
  fail "reason=copy_survives_removal"
# Un PGOPTIONS redéfini doit reprendre les réglages de journal.
# shellcheck disable=SC2016  # texte littéral du script du Job
if grep 'PGOPTIONS=' "$work/job.sh" | grep -v -e '"\$PGOPTIONS ' -e 'log_min_error_statement=panic' | grep . >/dev/null; then
  fail "reason=pgoptions_overwritten"
fi

# Tirée à chaque passage : aucune valeur dans le dépôt.
secret="fictif-$$-$RANDOM"

# $1 cas, $2 sabotage (1 : la cible a déjà le mapping, le CREATE USER MAPPING du dump échoue),
# $3 fichier de réglages, $4 script du Job, $5 réglage de rôle restauré qui rétablit le texte au
# journal (1). Laisse out, rc et data/ (journaux) dans $work/$1.
run_case() {
  local case_dir="$work/$1" sabotage="$2" override="$5" line setting opts="" rc=0
  mkdir -p "$case_dir/sock" "$case_dir/data" "$case_dir/shim"
  [ "${#as_pg[@]}" = 0 ] || chown -R nobody:nogroup "$case_dir"
  while IFS= read -r line; do opts="$opts -c $line"; done <"$3"
  (
    cd "$case_dir"
    "${as_pg[@]+"${as_pg[@]}"}" "$bindir/initdb" -D "$case_dir/data" -U postgres -A trust --no-sync >initdb.log
    "${as_pg[@]+"${as_pg[@]}"}" "$bindir/pg_ctl" -D "$case_dir/data" -w -l "$case_dir/data/server.log" \
      -o "-k $case_dir/sock -c listen_addresses= -c fsync=off -c logging_collector=on -c log_destination=csvlog $opts" \
      start >/dev/null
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
  if [ "$override" = 1 ]; then
    for setting in "log_min_error_statement = 'error'" "log_statement = 'all'" "log_min_duration_statement = 0" \
      "log_min_duration_sample = 0" "log_transaction_sample_rate = 1"; do
      sql -c "alter role postgres set $setting"
    done
  fi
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
  cat "$case_dir/data/server.log" "$case_dir"/data/log/*.csv >"$case_dir/server.all"
}
rc_of() { cat "$work/$1/rc"; }
leaks() { grep -qF "$secret" "$1"; }
# $1 cas en échec : l'erreur est réelle et elle est dans le journal csv.
failed_on_restore() {
  { [ "$(rc_of "$1")" != 0 ] && grep -qx "ORILUE_RESTORE=FAIL reason=pg_restore" "$work/$1/out"; } ||
    fail "reason=$1_did_not_fail_on_pg_restore"
  grep -qF 'user mapping for ""orilue"" already exists' "$work/$1/server.all" ||
    fail "reason=$1_server_log_without_the_expected_error"
}

# Script du Job sans ses PGOPTIONS : les réglages du serveur restent seuls.
sed "s|^export PGOPTIONS=.*|export PGOPTIONS=''|" "$work/job.sh" >"$work/job.no-options.sh"
if cmp -s "$work/job.sh" "$work/job.no-options.sh"; then fail "reason=options_mutation_did_not_apply"; fi

# --- cas nominal avec réglages de rôle hostiles : PASS, les comptes sortent, aucun mot de passe
run_case ok 0 "$work/parameters" "$work/job.sh" 1
{ [ "$(rc_of ok)" = 0 ] && grep -qx "ORILUE_RESTORE=PASS" "$work/ok/out" &&
  grep -qx "public.articles=3" "$work/ok/out"; } || fail "reason=nominal $(tail -1 "$work/ok/out")"
if leaks "$work/ok/server.all"; then fail "reason=password_in_server_log_on_success"; fi

# Chaque réglage de durée ou d'échantillonnage, retiré de PGOPTIONS, fait fuir une restauration réussie.
for setting in log_min_duration_statement log_min_duration_sample log_transaction_sample_rate; do
  sed "/^export PGOPTIONS=/s| -c $setting=[-0-9]*||" "$work/job.sh" >"$work/job.$setting.sh"
  if cmp -s "$work/job.sh" "$work/job.$setting.sh"; then fail "reason=${setting}_mutation_did_not_apply"; fi
  run_case "$setting" 0 "$work/parameters" "$work/job.$setting.sh" 1
  leaks "$work/$setting/server.all" || fail "reason=${setting}_mutation_not_detected"
done

# --- restauration en échec avec un réglage de rôle hostile : aucun journal ne porte le mot de passe
run_case echec 1 "$work/parameters" "$work/job.sh" 1
failed_on_restore echec
if leaks "$work/echec/out"; then fail "reason=password_in_job_log"; fi
if leaks "$work/echec/server.all"; then fail "reason=password_in_server_log"; fi

# --- les réglages du serveur suffisent sans PGOPTIONS, tant que rien ne les annule
run_case serveur-seul 1 "$work/parameters" "$work/job.no-options.sh" 0
failed_on_restore serveur-seul
if leaks "$work/serveur-seul/server.all"; then fail "reason=password_with_server_settings_only"; fi

# --- mutation 1 : sans log_min_error_statement au serveur ni PGOPTIONS, le journal fuit
grep -v '^log_min_error_statement=' "$work/parameters" >"$work/parameters.mutant"
run_case mutation-serveur 1 "$work/parameters.mutant" "$work/job.no-options.sh" 0
leaks "$work/mutation-serveur/server.all" || fail "reason=server_mutation_not_detected"

# --- mutation 2 : sans PGOPTIONS, le réglage de rôle restauré fait fuir le journal
run_case mutation-options 1 "$work/parameters" "$work/job.no-options.sh" 1
leaks "$work/mutation-options/server.all" || fail "reason=options_mutation_not_detected"

# --- mutation 3 : sortie de pg_restore non jetée, le journal du Job porte le mot de passe
sed '/^pg_restore /s| >/dev/null 2>&1| |' "$work/job.sh" >"$work/job.mutant.sh"
if cmp -s "$work/job.sh" "$work/job.mutant.sh"; then fail "reason=job_mutation_did_not_apply"; fi
run_case mutation-job 1 "$work/parameters" "$work/job.mutant.sh" 0
leaks "$work/mutation-job/out" || fail "reason=job_mutation_not_detected"

# --- PLT-1088 : l'essai Postmill garde ces protections, ne lit que `postmill` et `postmillinngest`,
# et ne sort que des nombres et un verdict. Joué sur chaque Job : celui qui est branché et le corrigé.
# $1 dossier du Job sous k8s/ ; $2 nom du Job ; $3 verdicts d'échec permis ; $4 bases lues en plus.
postmill_job() {
echo "postmill job=$2"
pm="$work/$2"
data="$pm/data"
mkdir -p "$data" "$pm/sock"
kustomize build "$repo_root/k8s/applications/platform/postmill-restore-drill" >"$pm/render.yaml"
yq -r 'select(.kind == "Cluster") | .spec.postgresql.parameters | to_entries | .[] | .key + "=" + .value' \
  "$pm/render.yaml" >"$pm/parameters"
kustomize build "$repo_root/k8s/$1" >"$pm/check.yaml"
yq -r "select(.kind == \"Job\" and .metadata.name == \"$2\") | .spec.template.spec.containers[0].args[0]" \
  "$pm/check.yaml" >"$pm/job.sh"
[ -s "$pm/job.sh" ] || fail "reason=postmill_job_missing $2"
mkdir "$pm/secret"
echo postgres >"$pm/secret/username"
echo fictif >"$pm/secret/password"
sed "s|/secret/|$pm/secret/|g" "$pm/job.sh" >"$pm/job.local.sh"
mv "$pm/job.local.sh" "$pm/job.sh"
# Les réglages `orilue`, plus `terse` au serveur et `terse` + `panic` aux sessions du Job.
[ "$(sort "$pm/parameters")" = "$({ cat "$work/parameters"; echo log_error_verbosity=terse; } | sort)" ] ||
  fail "reason=postmill_server_log_settings"
expected="$(grep '^export PGOPTIONS=' "$work/job.sh")"
expected="${expected%\'} -c log_error_verbosity=terse -c log_min_messages=panic'"
[ "$(grep '^export PGOPTIONS=' "$pm/job.sh")" = "$expected" ] || fail "reason=postmill_session_log_settings"
grep -q '^ *pg_restore --exit-on-error ' "$pm/job.sh" || fail "reason=postmill_restore_continues_on_error"
grep -qx 'exec 2>/dev/null' "$pm/job.sh" || fail "reason=postmill_stderr_not_discarded"
[ "$(yq -r 'select(.kind == "Cluster") | .spec.storage.storageClass' "$pm/render.yaml")" = longhorn-drill ] ||
  fail "reason=postmill_copy_survives_removal"

[ "${#as_pg[@]}" = 0 ] || chown -R nobody:nogroup "$pm"
opts=""
while IFS= read -r line; do opts="$opts -c $line"; done <"$pm/parameters"
(cd "$pm" && "${as_pg[@]+"${as_pg[@]}"}" "$bindir/initdb" -D "$data" -U postgres -A trust --no-sync >/dev/null)
# Journal au format CNPG (collecteur, csvlog) : lisible en entier après l'arrêt.
pm_start() {
  rm -rf "${data:?}/log" "$data/server.log"
  (cd "$pm" && "${as_pg[@]+"${as_pg[@]}"}" "$bindir/pg_ctl" -D "$data" -w -l "$data/server.log" \
    -o "-k $pm/sock -c listen_addresses= -c fsync=off -c logging_collector=on -c log_destination=csvlog $opts" \
    start >/dev/null)
}
pm_stop() {
  "${as_pg[@]+"${as_pg[@]}"}" "$bindir/pg_ctl" -D "$data" -m fast stop >/dev/null
  cat "$data/server.log" "$data"/log/*.csv >"$pm/server.all"
}
pm_start
sql() { "$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$pm/sock" -U postgres "$@"; }
for db in postmill postmillinngest; do
  sql -c "create role $db login" -c "create database $db owner $db"
done
for table in User Organization File ApiKey; do
  sql -d postmill -c "set role postmill; create table \"$table\" (v text); insert into \"$table\" values ('$secret')"
done
sql -d postmillinngest -c "set role postmillinngest; create table runs (v text); insert into runs values ('$secret'), ('$secret')"
sql -c 'alter system set log_connections = on'
pm_stop
pm_start

# Le dump ne passe que par le tube : pg_restore note que son entrée est un tube et qu'aucun fichier
# n'existe dans le répertoire temporaire du Job.
mkdir "$pm/shim" "$pm/jobtmp"
cat >"$pm/shim/pg_restore" <<SHIM
#!/usr/bin/env bash
[ -p /dev/stdin ] && : >>"$pm/piped"
[ -z "\$(find "$pm/jobtmp" -type f)" ] || : >>"$pm/dump-file"
[ -z "\${RESTORE_EXIT:-}" ] || exit "\$RESTORE_EXIT"
exec "$bindir/pg_restore" "\$@"
SHIM
# DUMP_CUT : flux coupé à N octets ; DUMP_EXIT : code de sortie imposé après le flux.
cat >"$pm/shim/pg_dump" <<SHIM
#!/usr/bin/env bash
if [ -n "\${DUMP_CUT:-}" ]; then
  "$bindir/pg_dump" "\$@" | head -c "\$DUMP_CUT"
else
  "$bindir/pg_dump" "\$@"
fi
rc=\$?
exit "\${DUMP_EXIT:-\$rc}"
SHIM
chmod +x "$pm/shim/pg_restore" "$pm/shim/pg_dump"

run_job() { # $1 script ; sortie dans $pm/out, message de fin du conteneur dans $pm/end
  PATH="$pm/shim:$bindir:$PATH" PGHOST="$pm/sock" PGUSER=postgres TERMINATION_LOG="$pm/end" \
    TMPDIR="$pm/jobtmp" bash -ec "$(cat "$1")" >"$pm/out" 2>&1
}
verdicts=$3
only_numbers() {
  if grep -Evq "^(postmill(inngest)?_(tables|rows)=[0-9]+|postmill_table_[A-Za-z]+=[0-9]+|POSTMILL_RESTORE=(PASS|($verdicts) reason=[a-z_]+))\$" "$pm/out"; then return 1; fi
}

run_job "$pm/job.sh" || fail "reason=postmill_nominal $(tail -1 "$pm/out")"
{ only_numbers && grep -qx 'POSTMILL_RESTORE=PASS' "$pm/out" && grep -qx 'postmill_rows=4' "$pm/out" &&
  grep -qx 'postmillinngest_rows=2' "$pm/out" && grep -qx 'postmill_table_ApiKey=1' "$pm/out"; } ||
  fail "reason=postmill_nominal_output"
grep -q 'POSTMILL_RESTORE=PASS' "$pm/end" || fail "reason=postmill_termination_message"
{ [ -e "$pm/piped" ] && [ ! -e "$pm/dump-file" ] && [ -z "$(find "$pm/jobtmp" -type f)" ]; } ||
  fail "reason=postmill_dump_on_disk"
if grep -Eq 'mktemp|pg_dump .* (-f|--file)' "$pm/job.sh"; then fail "reason=postmill_dump_on_disk"; fi
pm_stop
read_dbs=$(sed -n 's/.*connection authorized:.* database=\([a-z_]*\).*/\1/p' "$pm/server.all" | sort -u | tr '\n' ' ')
[ "$read_dbs" = "$4postmill postmill_relu postmillinngest postmillinngest_relu " ] ||
  fail "reason=postmill_databases_read $read_dbs"

drop_relu() {
  sql -c 'drop database if exists postmill_relu' -c 'drop database if exists postmillinngest_relu'
}
# $1 cas, $2 raison attendue ; le reste : réglages des doublures. Un bout du tube en échec : jamais
# PASS, et la raison désigne le bon bout.
broken_pipe_case() {
  local name=$1 want=$2
  shift 2
  pm_start
  drop_relu
  # shellcheck disable=SC2163 # "$@" porte des affectations NOM=valeur
  if (export "$@"; run_job "$pm/job.sh"); then fail "reason=postmill_${name}_accepted"; fi
  pm_stop
  { grep -qx "POSTMILL_RESTORE=FAIL reason=$want" "$pm/out" && only_numbers; } ||
    fail "reason=postmill_${name}_output $(tail -1 "$pm/out")"
}
broken_pipe_case flux_coupe pg_dump_postmill DUMP_CUT=2000 DUMP_EXIT=1
# Flux complet et comptes égaux, mais pg_dump sort en échec : seul son code le dit.
broken_pipe_case dump_en_echec pg_dump_postmill DUMP_EXIT=1
broken_pipe_case restore_en_echec pg_restore_postmill DUMP_EXIT=141 RESTORE_EXIT=1
# Mutation : sans le code de pg_dump, le même échec passe.
# shellcheck disable=SC2016 # motifs littéraux du script du Job
sed -e '/case "\${status\[0\]}"/d' -e '/\[ "\${status\[0\]}" = 0 \]/d' "$pm/job.sh" >"$pm/job.status.sh"
if cmp -s "$pm/job.sh" "$pm/job.status.sh"; then fail "reason=postmill_status_mutation_did_not_apply"; fi
pm_start
drop_relu
(export DUMP_EXIT=1; run_job "$pm/job.status.sh") || fail "reason=postmill_status_mutation_not_detected"
pm_stop

# Ligne fautive à la relecture : la contrainte accepte la source et refuse la copie, et l'erreur cite
# la valeur dans son message même (`invalid input syntax`), que `terse` ne retire pas.
pm_start
drop_relu
sql -d postmill >/dev/null <<'SQL'
set role postmill;
create function refuse_relu(v text) returns boolean language plpgsql as
  $$ begin if current_database() = 'postmill_relu' then perform v::int; end if; return true; end $$;
alter table "User" add constraint refuse_relu check (public.refuse_relu(v));
SQL
pm_stop

# $1 script du Job : le joue sur un journal serveur vide, la restauration doit échouer.
run_failing_job() {
  pm_start
  sql -c 'drop database if exists postmill_relu'
  if run_job "$1"; then fail "reason=postmill_failure_accepted"; fi
  pm_stop
  grep -qx 'POSTMILL_RESTORE=FAIL reason=pg_restore_postmill' "$pm/out" || fail "reason=postmill_failure_output"
}
run_failing_job "$pm/job.sh"
only_numbers || fail "reason=postmill_failure_output_not_numbers"
if grep -qF "$secret" "$pm/out" "$pm/end" "$pm/server.all"; then fail "reason=postmill_value_leaked"; fi

# Mutations : la valeur est bien dans la ligne fautive. Sans `panic`, le journal serveur la porte
# malgré `terse` ; sans le rejet de stderr, le journal du Job la porte.
sed 's| -c log_min_messages=panic||' "$pm/job.sh" >"$pm/job.messages.sh"
sed '/^exec 2>\/dev\/null$/d' "$pm/job.sh" >"$pm/job.stderr.sh"
for mutant in messages stderr; do
  if cmp -s "$pm/job.sh" "$pm/job.$mutant.sh"; then fail "reason=postmill_${mutant}_mutation_did_not_apply"; fi
done
run_failing_job "$pm/job.messages.sh"
grep -qF "$secret" "$pm/server.all" || fail "reason=postmill_messages_mutation_not_detected"
run_failing_job "$pm/job.stderr.sh"
grep -qF "$secret" "$pm/out" || fail "reason=postmill_stderr_mutation_not_detected"
}

# Tout Job qui lit le mot de passe superutilisateur de la copie est joué : aucun n'échappe au test.
readers=$(grep -rl 'postmill-restore-superuser' "$repo_root/k8s" | xargs grep -l '^kind: Job$' | sed "s|^$repo_root/k8s/||" | sort)
[ "$readers" = "applications/platform/postmill-restore-check/verify-job.yaml
optional/postmill-restore-verify/verify-job.yaml" ] || fail "reason=postmill_job_not_covered $readers"
postmill_job applications/platform/postmill-restore-check postmill-restore-verify 'FAIL|NOT_PROVEN' ''
postmill_job optional/postmill-restore-verify postmill-restore-verify-2 'CONNECT_FAIL|EMPTY|INCOMPLETE|FAIL' 'postgres '

echo "ORILUE_RESTORE_DRILL_LOGS=PASS server=$("$bindir/postgres" --version | awk '{print $3}')"
