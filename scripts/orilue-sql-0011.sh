#!/usr/bin/env bash
# PLT-1185 : ecrit sur la sortie standard le SQL qui passe les migrations 0010 et 0011 d'Orilue, ou qui les retire.
# Il n'ouvre aucune connexion. Usage et droits : docs/operations/orilue-api.md.
#   bash scripts/orilue-sql-0011.sh passer|retirer <clone d'Orilue>
# A donner a une session superuser de la base `orilue`, avec ON_ERROR_STOP=1. Relancable : une migration deja passee est sautee.
set -euo pipefail
ref=81596a5c089776c468cac578bc06bfabbbc98a18 # le commit de l'image
sens="${1:-}" depot="${2:-}"
[[ "$sens" =~ ^(passer|retirer)$ && -n "$depot" ]] || { echo "usage: $0 passer|retirer <clone d'Orilue>" >&2; exit 2; }
# Lus avant la premiere ligne ecrite : un fichier absent n'envoie rien.
dossier=migrations
[ "$sens" = passer ] || dossier=rollback
f10="$(git -C "$depot" show "$ref:db/$dossier/0010_direction.sql")"
f11="$(git -C "$depot" show "$ref:db/$dossier/0011_agent_reader.sql")"

# Bonne base, primaire, 0009 passee ; puis l'identite de migration, hors de managed.roles (CNPG en changerait les droits).
cat <<'SQL'
\set ON_ERROR_STOP on
SET lock_timeout = '5s';
DO $$ BEGIN
    IF current_database() <> 'orilue' OR current_setting('cluster_name') <> 'pg-shared-homelab' OR pg_is_in_recovery() THEN
        RAISE EXCEPTION 'mauvais serveur';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'orilue' AND table_name = 'private_record'
                   AND column_name = 'exported_bytes') THEN
        RAISE EXCEPTION 'la migration 0009 manque';
    END IF;
    IF (SELECT count(*) FROM pg_roles WHERE rolname IN ('orilue_mcp_reader', 'orilue_mcp_writer') AND rolcanlogin) <> 2 THEN
        RAISE EXCEPTION 'les comptes orilue_mcp_reader et orilue_mcp_writer manquent';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'orilue_migration') THEN
        CREATE ROLE orilue_migration NOLOGIN;
    END IF;
END $$;
GRANT orilue_owner TO orilue_migration WITH ADMIN FALSE, SET TRUE, INHERIT FALSE;
SELECT to_regclass('orilue.direction_version') IS NOT NULL AS a10,
       EXISTS (SELECT 1 FROM pg_policies WHERE policyname = 'direction_version_agent_reader_select') AS a11 \gset
SET SESSION AUTHORIZATION orilue_migration;
SQL
if [ "$sens" = passer ]; then
  printf '%s\n' '\if :a10' '\else' "$f10" '\endif' '\if :a11' '\else' "$f11" '\endif'
  apres='GRANT CONNECT ON DATABASE orilue TO orilue_mcp_reader, orilue_mcp_writer;'
  attendu=true
else
  printf '%s\n' '\if :a11' "$f11" '\endif' '\if :a10' "$f10" '\endif'
  apres='REVOKE CONNECT ON DATABASE orilue FROM orilue_mcp_reader, orilue_mcp_writer;'
  attendu=false
fi
cat <<SQL
RESET SESSION AUTHORIZATION;
$apres
DROP ROLE orilue_migration;
SELECT CASE WHEN (to_regclass('orilue.direction_version') IS NOT NULL) = $attendu
             AND EXISTS (SELECT 1 FROM pg_policies WHERE policyname = 'direction_version_agent_reader_select') = $attendu
             AND has_database_privilege('orilue_mcp_reader', 'orilue', 'CONNECT') = $attendu
             AND has_database_privilege('orilue_mcp_writer', 'orilue', 'CONNECT') = $attendu
            THEN 'ORILUE_SQL_0011=PASS $sens' ELSE 'ORILUE_SQL_0011=FAIL $sens' END;
SQL
