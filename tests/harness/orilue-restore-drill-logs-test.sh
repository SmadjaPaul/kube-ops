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
  sql -c 'create role orilue login' -c 'create role orilue_owner nologin' -c 'create database orilue owner orilue'
  sql -d orilue >/dev/null <<SQL
create extension postgres_fdw;
grant usage on foreign data wrapper postgres_fdw to orilue;
grant create on schema public to orilue;
set role orilue;
create server miniflux foreign data wrapper postgres_fdw options (host 'base.invalid', dbname 'miniflux');
create user mapping for orilue server miniflux options (user 'lecteur_fictif', password '$secret');
create table articles (id int primary key);
insert into articles values (1), (2), (3);
reset role;
-- Second propriétaire et RLS forcée, comme le schéma de l'API (PLT-1179).
create schema orilue authorization orilue_owner;
set role orilue_owner;
create table orilue.private_record (id int primary key);
insert into orilue.private_record values (1), (2);
alter table orilue.private_record enable row level security;
alter table orilue.private_record force row level security;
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
create extension postgres_fdw;
grant usage on foreign data wrapper postgres_fdw to orilue;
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
  grep -qx "public.articles=3" "$work/ok/out" && grep -qx "orilue.private_record=2" "$work/ok/out"; } || fail "reason=nominal $(tail -1 "$work/ok/out")"
if leaks "$work/ok/server.all"; then fail "reason=password_in_server_log_on_success"; fi

# Témoin négatif : une copie qui perd les propriétaires est refusée, même avec des comptes égaux.
sed 's|pg_restore -d orilue_relu|pg_restore --no-owner -d orilue_relu|' "$work/job.sh" >"$work/job.no-owner.sh"
if cmp -s "$work/job.sh" "$work/job.no-owner.sh"; then fail "reason=owner_mutation_did_not_apply"; fi
run_case sans-proprietaires 0 "$work/parameters" "$work/job.no-owner.sh" 0
grep -qx "ORILUE_RESTORE=FAIL reason=owners_differ" "$work/sans-proprietaires/out" || fail "reason=lost_owners_not_seen"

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

echo "ORILUE_RESTORE_DRILL_LOGS=PASS server=$("$bindir/postgres" --version | awk '{print $3}')"
