#!/usr/bin/env bash
# PLT-1207 : ecrit sur la sortie standard le SQL qui passe les migrations 0012 et 0013 d'Orilue, ou qui les retire.
# Il n'ouvre aucune connexion. Usage et droits : docs/operations/orilue-api.md.
#   bash scripts/orilue-sql-0013.sh passer|retirer <clone d'Orilue>
# A donner a une session superuser de la base `orilue`, avec ON_ERROR_STOP=1. Relancable : une migration deja passee est sautee.
set -euo pipefail
ref=a061600dde9186dd5aa580a8ac8a6dfe8664a644 # le commit de l'image
sens="${1:-}" depot="${2:-}"
[[ "$sens" =~ ^(passer|retirer)$ && -n "$depot" ]] || { echo "usage: $0 passer|retirer <clone d'Orilue>" >&2; exit 2; }
# Lus avant la premiere ligne ecrite : un fichier absent n'envoie rien.
dossier=migrations
[ "$sens" = passer ] || dossier=rollback
f12="$(git -C "$depot" show "$ref:db/$dossier/0012_declared_measure.sql")"
f13="$(git -C "$depot" show "$ref:db/$dossier/0013_agent_space.sql")"

# Bonne base, primaire, 0011 passee ; puis l'identite de migration, hors de managed.roles (CNPG en changerait les droits).
cat <<'SQL'
\set ON_ERROR_STOP on
SET lock_timeout = '5s';
DO $$ BEGIN
    IF current_database() <> 'orilue' OR current_setting('cluster_name') <> 'pg-shared-homelab' OR pg_is_in_recovery() THEN
        RAISE EXCEPTION 'mauvais serveur';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE policyname = 'direction_version_agent_reader_select') THEN
        RAISE EXCEPTION 'la migration 0011 manque';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'orilue_migration') THEN
        CREATE ROLE orilue_migration NOLOGIN;
    END IF;
END $$;
GRANT orilue_owner TO orilue_migration WITH ADMIN FALSE, SET TRUE, INHERIT FALSE;
SELECT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'orilue.direction_version'::regclass
               AND conname = 'direction_version_key_or_day') AS a12,
       to_regprocedure('orilue.open_agent_space(text, text, text)') IS NOT NULL AS a13 \gset
SET SESSION AUTHORIZATION orilue_migration;
SQL
if [ "$sens" = passer ]; then
  printf '%s\n' '\if :a12' '\else' "$f12" '\endif' '\if :a13' '\else' "$f13" '\endif'
  attendu=true
else
  printf '%s\n' '\if :a13' "$f13" '\endif' '\if :a12' "$f12" '\endif'
  attendu=false
fi
cat <<SQL
RESET SESSION AUTHORIZATION;
DROP ROLE orilue_migration;
SELECT CASE WHEN EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'orilue.direction_version'::regclass
                         AND conname = 'direction_version_key_or_day') = $attendu
             AND (to_regprocedure('orilue.open_agent_space(text, text, text)') IS NOT NULL) = $attendu
             AND (to_regclass('orilue.agent_opening') IS NOT NULL) = $attendu
            THEN 'ORILUE_SQL_0013=PASS $sens' ELSE 'ORILUE_SQL_0013=FAIL $sens' END;
SQL
