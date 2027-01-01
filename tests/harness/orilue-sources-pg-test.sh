#!/usr/bin/env bash
# PLT-1181 : les `*-read.sql`, `*-load.sql`, la commande du CronJob et les `grants.sql`, joués sur un PostgreSQL
# jetable (socket Unix, aucun port), données fictives. Colonnes relevées sur SparkyFitness 1.13.2 et Vikunja 2.8.0.
# Cas : droits (exacts, un droit en trop refusé), chargement, rejeu, correction, suppression, sujet en double, panne de source, colonne non accordée, colonne disparue,
# base recréée, aucun propriétaire admis, fonctions (politiques refaites, ALTER TYPE, RLS forcée).
# Prérequis : binaires serveur PostgreSQL (PG_BINDIR, sinon pg_config, sinon /usr/lib/postgresql). Absents = FAIL.
# shellcheck disable=SC2016 # les `$` entre apostrophes sont du SQL
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
pipeline=k8s/applications/platform/orilue/pipeline.yaml
case_id=setup
fail() {
  echo "ORILUE_SOURCES=FAIL case=$case_id $*" >&2
  exit 1
}
ok() { echo "ORILUE_SOURCES case=$case_id PASS"; }
expect() { # <quoi> <attendu> <obtenu>
  [ "$2" = "$3" ] || fail "$1 : attendu [$2], obtenu [$3]"
}

grep -q 'image: vikunja/vikunja:2\.8\.0@' k8s/applications/catalog/vikunja/deployment.yaml ||
  fail "version de Vikunja changee : relire users et tasks"
[ "$(grep -c 'v1\.13\.2' k8s/bootstrap/argocd-root/personal-sparkyfitness-application.yaml)" = 4 ] ||
  fail "version de SparkyFitness changee : relire user, account, exercise_entries et leurs politiques"

bindir="${PG_BINDIR:-}"
if [ -z "$bindir" ] && command -v pg_config >/dev/null 2>&1; then
  bindir="$(pg_config --bindir)"
fi
if [ ! -x "$bindir/initdb" ]; then
  bindir="$(find /usr/lib/postgresql -maxdepth 3 -name initdb 2>/dev/null | sort -V | tail -1)"
  bindir="${bindir%/initdb}"
fi
[ -x "$bindir/initdb" ] || fail "reason=postgresql_server_binaries_missing (PG_BINDIR)"
unset LC_ALL
export LC_MESSAGES=C

# /tmp en dur : le chemin d'une socket Unix est limité à ~100 caractères.
work="$(mktemp -d /tmp/orilue.XXXXXX)"
as_pg=()
if [ "$(id -u)" = 0 ]; then
  as_pg=(setpriv --reuid=nobody --regid=nogroup --clear-groups)
  chown nobody:nogroup "$work"
fi
pg() { (cd "$work" && ${as_pg[@]+"${as_pg[@]}"} "$@"); }
trap 'pg "$bindir/pg_ctl" -D "$work/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
pg "$bindir/initdb" -D "$work/data" -U postgres -A trust --no-sync >/dev/null 2>&1 || fail "reason=initdb"
pg "$bindir/pg_ctl" -D "$work/data" -w -l "$work/data/server.log" -o "-k $work -c listen_addresses= -c fsync=off" start >/dev/null

as() { # <rôle> <base> <arguments psql...>
  local role="$1" db="$2"
  shift 2
  "$bindir/psql" -X -q -tA -v ON_ERROR_STOP=1 -h "$work" -U "$role" -d "$db" "$@"
}
sql() { PGOPTIONS='-c client_min_messages=warning' as postgres "$1"; } # <base> : SQL sur l'entrée standard
query() { as postgres orilue -c "$1"; }

mkdir "$work/sql" "$work/run"
for f in sparkyfitness-read sparkyfitness-load vikunja-read vikunja-load; do
  yq -r "select(.kind == \"ConfigMap\" and .metadata.name == \"orilue-sql\") | .data[\"$f.sql\"]" "$pipeline" >"$work/sql/$f.sql"
  grep -q '[A-Z]' "$work/sql/$f.sql" || fail "reason=empty_sql file=$f.sql"
done

run() { # <source> : la commande du conteneur <source> du CronJob livre ; job_rc, job_out
  rm -f "${work:?}/run/"*
  job_rc=0
  local command
  command="$(yq -r "select(.kind == \"CronJob\") | .spec.jobTemplate.spec.template.spec.containers[] | select(.name == \"$1\") | .args[0]" "$pipeline")"
  [ -n "$command" ] || fail "conteneur $1 absent du CronJob"
  command="${command//\/tmp/$work/run}"
  command="${command//\/sql\//$work/sql/}"
  job_out="$(env PATH="$bindir:$PATH" PGHOST="$work" PGDATABASE=orilue PGUSER=orilue SRC_HOST="$work" SRC_PASSWORD=fictif sh -ec "$command" 2>&1)" || job_rc=$?
}
load_ok() {
  run "$1"
  [ "$job_rc" = 0 ] || fail "$1 devait reussir (exit $job_rc) : $job_out"
}
load_ko() { # <source> <motif>
  run "$1"
  [ "$job_rc" != 0 ] || fail "$1 devait echouer"
  grep -qE "$2" <<<"$job_out" || fail "$1 : echec pour une autre raison que [$2] : $job_out"
}

# p1 et p2 sont les deux sujets admis.
p1="$(printf '1%.0s' {1..64})"
p2="$(printf '2%.0s' {1..64})"
uid() { printf '00000000-0000-0000-0000-%012d' "$1"; }

# Droits des manifestes : role tel que database.yaml le declare, grants.sql joue par le proprietaire de la base.
declare -A owner=([sparkyfitness]=sparky_admin [vikunja]=vikunja)
declare -A grants_file=([sparkyfitness]=k8s/optional/sparkyfitness/orilue-lecture.yaml [vikunja]=k8s/applications/catalog/vikunja/orilue-lecture.yaml)
declare -A database_file=([sparkyfitness]=k8s/optional/sparkyfitness/database.yaml [vikunja]=k8s/applications/catalog/vikunja/database.yaml)
role_flags() { # <source> : superuser createdb createrole bypassrls du role declare
  yq -r 'select(.kind == "Cluster") | .spec.managed.roles[] | select(.name == "orilue_lecture") | [.superuser, .createdb, .createrole, .bypassrls // false] | join(" ")' "${database_file[$1]}"
}
grant_sources() {
  local db
  [ "$(role_flags sparkyfitness)" = "false false false false" ] || fail "role sparkyfitness : $(role_flags sparkyfitness)"
  [ "$(role_flags vikunja)" = "false false false false" ] || fail "role vikunja : $(role_flags vikunja)"
  for db in sparkyfitness vikunja; do
    yq -r 'select(.kind == "ConfigMap") | .data["grants.sql"]' "${grants_file[$db]}" >"$work/sql/$db-grants.sql"
    as "${owner[$db]}" "$db" -f "$work/sql/$db-grants.sql" >/dev/null || fail "grants.sql $db"
  done
}
grants_ko() { # <source> : un droit de plus fait echouer la tache de droits
  local out
  out="$(as "${owner[$1]}" "$1" -f "$work/sql/$1-grants.sql" 2>&1)" && fail "droit en trop accepte : $1"
  grep -q 'droits inattendus' <<<"$out" || fail "refus inattendu ($1) : $out"
}

create_sparkyfitness() {
  sql postgres <<<'DROP DATABASE IF EXISTS sparkyfitness WITH (FORCE); CREATE DATABASE sparkyfitness OWNER sparky_admin;'
  sql sparkyfitness <<SQL
SET ROLE sparky_admin;
CREATE TABLE "user" (id uuid PRIMARY KEY, email text NOT NULL, banned boolean DEFAULT false);
CREATE TABLE account (user_id uuid NOT NULL, provider_id text NOT NULL, account_id text NOT NULL, access_token text);
CREATE TABLE exercise_entries (id uuid PRIMARY KEY, user_id uuid NOT NULL, entry_date date DEFAULT CURRENT_DATE,
  duration_minutes numeric NOT NULL, exercise_preset_entry_id uuid, notes text DEFAULT 'note fictive');
-- Comme l'amont : RLS active, la ligne n'est visible qu'à sa personne (paramètre de session).
ALTER TABLE exercise_entries ENABLE ROW LEVEL SECURITY;
CREATE POLICY select_policy ON exercise_entries FOR SELECT TO PUBLIC USING (user_id::text = current_setting('app.user_id', true));
-- Comme l'amont : l'application a ses droits explicites ; une fonction SECURITY DEFINER reste ouverte à tous.
GRANT USAGE ON SCHEMA public TO sparky_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO sparky_app;
CREATE FUNCTION public.find_user_by_email(p text) RETURNS uuid LANGUAGE sql SECURITY DEFINER
  AS 'SELECT id FROM public."user" WHERE email = p';
-- 1, 2 : admis ; 3 : banni ; 4, 5 : sujet partagé ; 6 : deux sujets ; 7 : sans lien ; 8 : sujet mal formé.
INSERT INTO "user" SELECT ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid, n || '@exemple.invalid', n = 3 FROM generate_series(1, 8) n;
INSERT INTO account (user_id, provider_id, account_id) VALUES
  ('$(uid 1)', 'authentik', '$p1'), ('$(uid 2)', 'authentik', '$p2'), ('$(uid 3)', 'authentik', repeat('3', 64)),
  ('$(uid 4)', 'authentik', repeat('4', 64)), ('$(uid 5)', 'authentik', repeat('4', 64)),
  ('$(uid 6)', 'authentik', repeat('6', 64)), ('$(uid 6)', 'authentik', repeat('7', 64)),
  ('$(uid 7)', 'credential', '7'), ('$(uid 8)', 'authentik', 'court');
-- Séance groupée (101 + 102), séance seule (103), résumé de montre à durée nulle (104), celle de p2 (105).
INSERT INTO exercise_entries (id, user_id, entry_date, duration_minutes, exercise_preset_entry_id) VALUES
  ('$(uid 101)', '$(uid 1)', '2026-12-01', 20, '$(uid 900)'), ('$(uid 102)', '$(uid 1)', '2026-12-01', 25, '$(uid 900)'),
  ('$(uid 103)', '$(uid 1)', '2026-06-01', 30, NULL), ('$(uid 104)', '$(uid 1)', '2026-12-01', 0, NULL),
  ('$(uid 105)', '$(uid 2)', '2026-12-02', 40, NULL);
INSERT INTO exercise_entries (id, user_id, entry_date, duration_minutes)
  SELECT ('00000000-0000-0000-0000-' || lpad((200 + n)::text, 12, '0'))::uuid,
         ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid, '2026-12-03', 10 FROM generate_series(3, 8) n;
SQL
}

create_vikunja() {
  local issuer=https://auth.smadja.dev/application/o/vikunja/
  sql postgres <<<'DROP DATABASE IF EXISTS vikunja WITH (FORCE); CREATE DATABASE vikunja OWNER vikunja;'
  sql vikunja <<SQL
SET ROLE vikunja;
CREATE TABLE users (id bigint PRIMARY KEY, subject text, issuer text, status int DEFAULT 0, bot_owner_id bigint,
  deletion_scheduled_at timestamp, email text);
CREATE TABLE tasks (id bigint PRIMARY KEY, title text DEFAULT 'titre fictif', description text, done_at timestamp,
  due_date timestamp, created_by_id bigint NOT NULL, deleted_at timestamp);
-- 1, 2 : admis ; 3 : inactif ; 4 : robot ; 5 : en suppression ; 6, 7 : sujet partagé ; 8 : compte local.
INSERT INTO users (id, subject, issuer) SELECT n, repeat(n::text, 64), '$issuer' FROM generate_series(1, 5) n;
UPDATE users SET status = 2 WHERE id = 3;
UPDATE users SET bot_owner_id = 1 WHERE id = 4;
UPDATE users SET deletion_scheduled_at = '2027-02-01' WHERE id = 5;
INSERT INTO users (id, subject, issuer) VALUES (6, repeat('6', 64), '$issuer'), (7, repeat('6', 64), '$issuer'), (8, NULL, NULL);
-- 1 échéance, 2 terminée, 3 sans date, 4 date zéro, 5 à la corbeille, 6 de p2 ; 13 à 18 : comptes refusés.
INSERT INTO tasks (id, due_date, done_at, created_by_id, deleted_at) VALUES
  (1, '2027-01-10 08:00', NULL, 1, NULL), (2, NULL, '2026-12-20 09:00', 1, NULL), (3, NULL, NULL, 1, NULL),
  (4, '0001-01-01', '0001-01-01', 1, '0001-01-01'), (5, '2027-01-11', NULL, 1, '2026-12-30'), (6, '2027-01-12', NULL, 2, NULL);
INSERT INTO tasks (id, due_date, created_by_id) SELECT 10 + n, '2027-01-15', n FROM generate_series(3, 8) n;
SQL
}

sql postgres <<'SQL'
CREATE ROLE orilue LOGIN;
CREATE ROLE orilue_lecture LOGIN;
CREATE ROLE sparky_admin LOGIN;
CREATE ROLE sparky_app LOGIN;
CREATE ROLE lecteur_tiers LOGIN;
CREATE ROLE vikunja LOGIN;
CREATE DATABASE orilue OWNER orilue;
SQL
create_sparkyfitness
create_vikunja
grant_sources

sessions() {
  query "SELECT coalesce(string_agg(format('%s:%s:%s', left(subject, 1), entry_date, duration_minutes), ',' ORDER BY subject, entry_date), '') FROM landing.sparkyfitness_sessions;"
}
tasks() {
  query "SET timezone = 'UTC'; SELECT coalesce(string_agg(format('%s:%s:%s:%s', left(subject, 1), task_id, to_char(due_at, 'MM-DD HH24'), to_char(done_at, 'MM-DD HH24')), ',' ORDER BY task_id), '') FROM landing.vikunja_tasks;"
}
raw() { # toutes les lignes, extracted_at et synced_at compris : prouve que rien n'a été réécrit
  query "SELECT t::text FROM landing.sparkyfitness_sessions t ORDER BY subject, entry_date;
         SELECT t::text FROM landing.vikunja_tasks t ORDER BY task_id;
         SELECT t::text FROM landing.source_state t ORDER BY source_id;"
}

case_id=droits
for db in sparkyfitness vikunja; do as "${owner[$db]}" "$db" -f "$work/sql/$db-grants.sql" >/dev/null || fail "rejeu des droits $db"; done
sql sparkyfitness <<<'GRANT SELECT (email) ON public."user" TO orilue_lecture;'
grants_ko sparkyfitness
sql sparkyfitness <<<'REVOKE SELECT (email) ON public."user" FROM orilue_lecture;'
sql postgres <<<'ALTER ROLE orilue_lecture BYPASSRLS;'
grants_ko sparkyfitness
sql postgres <<<'ALTER ROLE orilue_lecture NOBYPASSRLS;'
sql sparkyfitness <<<'GRANT EXECUTE ON FUNCTION orilue_lecture.comptes() TO orilue_lecture;'
grants_ko sparkyfitness
sql sparkyfitness <<<'REVOKE EXECUTE ON FUNCTION orilue_lecture.comptes() FROM orilue_lecture;'
out="$(as orilue_lecture sparkyfitness -c 'SELECT * FROM orilue_lecture.comptes()' 2>&1)" && fail "comptes() ouvert au lecteur"
sql vikunja <<<'GRANT DELETE ON public.tasks TO orilue_lecture;'
grants_ko vikunja
sql vikunja <<<'REVOKE DELETE ON public.tasks FROM orilue_lecture;'
ok

case_id=schema-public
as sparky_app sparkyfitness -c 'SELECT count(*) FROM public."user"' >/dev/null || fail "l'application a perdu son accès"
out="$(as orilue_lecture sparkyfitness -c "SELECT public.find_user_by_email('1@exemple.invalid')" 2>&1)" && fail "fonction amont appelable"
grep -q 'permission denied for schema public' <<<"$out" || fail "refus inattendu : $out"
# Un rôle qui ne tient USAGE que de PUBLIC : la tâche échoue et ne retire rien.
sql sparkyfitness <<<'GRANT USAGE ON SCHEMA public TO PUBLIC; GRANT SELECT ON public.account TO lecteur_tiers;'
grants_ko sparkyfitness
as lecteur_tiers sparkyfitness -c 'SELECT count(*) FROM public.account' >/dev/null || fail "REVOKE non annulé"
sql sparkyfitness <<<'REVOKE SELECT ON public.account FROM lecteur_tiers;'
as sparky_admin sparkyfitness -f "$work/sql/sparkyfitness-grants.sql" >/dev/null 2>&1 || fail "rejeu"
ok

case_id=chargement
load_ok sparkyfitness
load_ok vikunja
expect seances "1:2026-06-01:30,1:2026-12-01:45,2:2026-12-02:40" "$(sessions)"
expect taches "1:1:01-10 08:,1:2::12-20 09,2:6:01-12 00:" "$(tasks)"
ok

case_id=rejeu
before="$(sessions);$(tasks)"
load_ok sparkyfitness
load_ok vikunja
expect contenu "$before" "$(sessions);$(tasks)"
ok

case_id=correction
sql sparkyfitness <<<"UPDATE exercise_entries SET duration_minutes = 35, entry_date = '2025-01-01' WHERE id = '$(uid 103)';"
sql vikunja <<<"UPDATE tasks SET due_date = '2025-01-01 07:00' WHERE id = 1; UPDATE tasks SET done_at = NULL, due_date = '2027-02-02' WHERE id = 2;"
load_ok sparkyfitness
load_ok vikunja
expect seances "1:2025-01-01:35,1:2026-12-01:45,2:2026-12-02:40" "$(sessions)"
expect taches "1:1:01-01 07:,1:2:02-02 00:,2:6:01-12 00:" "$(tasks)"
ok

case_id=suppression
sql sparkyfitness <<<"DELETE FROM exercise_entries WHERE id IN ('$(uid 101)', '$(uid 105)');"
sql vikunja <<<"DELETE FROM tasks WHERE id = 6; UPDATE tasks SET deleted_at = now() WHERE id = 1;"
load_ok sparkyfitness
load_ok vikunja
expect seances "1:2025-01-01:35,1:2026-12-01:25" "$(sessions)"
expect taches "1:2:02-02 00:" "$(tasks)"
ok

case_id=sujet-en-double
before="$(raw)"
# p1 porté par un second compte, puis un second sujet sur le compte de p1 : arrêt, rien d'effacé ni d'avancé.
sql sparkyfitness <<<"INSERT INTO account (user_id, provider_id, account_id) VALUES ('$(uid 7)', 'authentik', '$p1');"
load_ko sparkyfitness 'sujet en double dans sparkyfitness'
sql sparkyfitness <<<"DELETE FROM account WHERE user_id = '$(uid 7)' AND provider_id = 'authentik';
  INSERT INTO account (user_id, provider_id, account_id) VALUES ('$(uid 1)', 'authentik', repeat('9', 64));"
load_ko sparkyfitness 'sujet en double dans sparkyfitness'
sql sparkyfitness <<<"DELETE FROM account WHERE account_id = repeat('9', 64);"
sql vikunja <<<"UPDATE users SET subject = '$p1' WHERE id = 8;"
load_ko vikunja 'sujet en double dans vikunja'
sql vikunja <<<'UPDATE users SET subject = NULL WHERE id = 8;'
expect landing "$before" "$(raw)"
ok

case_id=panne-source
before="$(raw)"
for db in sparkyfitness vikunja; do
  sql postgres <<<"ALTER DATABASE $db ALLOW_CONNECTIONS false;"
  load_ko "$db" 'not currently accepting connections'
  sql postgres <<<"ALTER DATABASE $db ALLOW_CONNECTIONS true;"
done
expect landing "$before" "$(raw)"
ok

case_id=colonne-non-accordee
for refused in 'sparkyfitness SELECT email FROM public."user"' 'sparkyfitness SELECT access_token FROM public.account' \
  'sparkyfitness SELECT duration_minutes FROM public.exercise_entries' 'sparkyfitness SELECT id FROM public."user"' \
  'sparkyfitness SELECT notes FROM public.exercise_entries' 'vikunja SELECT title FROM public.tasks' \
  'vikunja SELECT description FROM public.tasks' 'vikunja SELECT email FROM public.users' \
  'vikunja UPDATE public.tasks SET due_date = NULL' 'sparkyfitness DELETE FROM public.exercise_entries'; do
  out="$(as orilue_lecture "${refused%% *}" -c "${refused#* }" 2>&1)" && fail "accepte : $refused"
  grep -q 'permission denied' <<<"$out" || fail "refus inattendu ($refused) : $out"
done
ok

case_id=fonctions
# Seules personne, date et durée sortent.
expect colonnes "proprietaire|jour|duree" "$(as orilue_lecture sparkyfitness -A -c 'SELECT * FROM orilue_lecture.seances() LIMIT 0' -P footer=off -P tuples_only=off)"
# SparkyFitness refait ses politiques au démarrage et migre ses types : la lecture continue.
before="$(sessions)"
sql sparkyfitness <<SQL
SET ROLE sparky_admin;
DROP POLICY select_policy ON exercise_entries;
CREATE POLICY select_policy ON exercise_entries FOR ALL TO PUBLIC USING (false);
ALTER TABLE exercise_entries ALTER COLUMN duration_minutes TYPE integer, ALTER COLUMN entry_date TYPE timestamp;
ALTER TABLE account ALTER COLUMN account_id TYPE varchar(128), ALTER COLUMN provider_id TYPE varchar(64);
SQL
load_ok sparkyfitness
expect seances "$before" "$(sessions)"
# RLS forcée sur la table : erreur, jamais un résultat partiel.
before="$(raw)"
sql sparkyfitness <<<'ALTER TABLE exercise_entries FORCE ROW LEVEL SECURITY;'
load_ko sparkyfitness 'row-level security'
expect landing "$before" "$(raw)"
sql sparkyfitness <<<'ALTER TABLE exercise_entries NO FORCE ROW LEVEL SECURITY;'
ok

case_id=colonne-disparue
before="$(raw)"
sql sparkyfitness <<<'ALTER TABLE exercise_entries DROP COLUMN duration_minutes;'
sql vikunja <<<'ALTER TABLE tasks DROP COLUMN due_date;'
load_ko sparkyfitness 'duration_minutes does not exist'
load_ko vikunja 'due_date does not exist'
expect landing "$before" "$(raw)"
ok

case_id=base-recreee
create_sparkyfitness
create_vikunja
grant_sources
load_ko sparkyfitness 'base source sparkyfitness recreee'
load_ko vikunja 'base source vikunja recreee'
expect landing "$before" "$(raw)"
ok

case_id=aucun-proprietaire
query 'DELETE FROM landing.source_state;' >/dev/null
load_ok sparkyfitness
load_ok vikunja
before="$(raw)"
sql sparkyfitness <<<'UPDATE "user" SET banned = true;'
sql vikunja <<<'UPDATE users SET status = 2;'
load_ko sparkyfitness 'aucun proprietaire admis'
load_ko vikunja 'aucun proprietaire admis'
expect landing "$before" "$(raw)"
ok

echo "ORILUE_SOURCES=PASS"
