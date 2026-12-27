#!/usr/bin/env bash
# assistant-keys.yaml (SparkyFitness) : le SQL du manifeste, joué sur un PostgreSQL jetable (socket Unix, aucun port).
# La ligne inscrite est celle que SparkyFitness 1.13.2 attend pour la valeur que la passerelle calcule, en lecture
# seule ; jamais un administrateur, un compte ambigu ou un compte qui lit ceux des autres ; les lignes de la personne
# restent intactes ; rien sans graine, rien au journal du serveur ; arrêt si le schéma change.
# Échoue si la version de SparkyFitness change : relire alors sante-assistant.md.
# Prérequis : binaires serveur PostgreSQL (PG_BINDIR, sinon pg_config, sinon /usr/lib/postgresql). Absents = FAIL.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
dir=k8s/optional/sparkyfitness
fail() {
  echo "SPARKYFITNESS_ASSISTANT=FAIL $*" >&2
  exit 1
}

[ "$(grep -c 'v1\.13\.2' k8s/bootstrap/argocd-root/personal-sparkyfitness-application.yaml)" = 4 ] ||
  fail "version de SparkyFitness changee : relire le plugin apiKey, l'authentification, les outils et la RLS"
grep -qF '"sfassistant_" + sha256.encode("${SPARKYFITNESS_ASSISTANT_SEED:-absent}:sparkyfitness:" + jwt.sub)' \
  k8s/applications/platform/mcp-gateway/config.yaml || fail "calcul de la passerelle different"
for f in apps-sparkyfitness.yaml apps-mcp-gateway.yaml; do
  grep -q 'sub_mode: hashed_user_id' "k8s/infrastructure/auth/authentik/extra/blueprints/$f" || fail "sub_mode de $f"
done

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
work="$(mktemp -d /tmp/sante.XXXXXX)"
as_pg=()
if [ "$(id -u)" = 0 ]; then
  as_pg=(setpriv --reuid=nobody --regid=nogroup --clear-groups)
  chown nobody:nogroup "$work"
fi
pg() { (cd "$work" && ${as_pg[@]+"${as_pg[@]}"} "$@"); }
trap 'pg "$bindir/pg_ctl" -D "$work/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
pg "$bindir/initdb" -D "$work/data" -U postgres -A trust --no-sync >/dev/null 2>&1 || fail "reason=initdb"
# log_statement=all : le journal du serveur ne doit montrer ni la graine ni une valeur calculee dans le texte.
pg "$bindir/pg_ctl" -D "$work/data" -w -l "$work/data/server.log" \
  -o "-k $work -c listen_addresses= -c fsync=off -c log_statement=all -c log_parameter_max_length=0" start >/dev/null
sql() { "$bindir/psql" -X -q -tA -v ON_ERROR_STOP=1 -h "$work" -U postgres -d postgres "$@"; }

python3 - "$dir/assistant-keys.yaml" >"$work/assistant-keys.sql" <<'PY'
import sys, yaml
print(next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d["kind"] == "ConfigMap")["data"]["assistant-keys.sql"])
PY

# Colonnes, types et défauts relevés après les migrations de SparkyFitness 1.13.2.
sql <<'SQL'
CREATE TABLE "user" (id uuid PRIMARY KEY, email text NOT NULL, role text DEFAULT 'user', banned boolean DEFAULT false);
CREATE TABLE account (user_id uuid NOT NULL REFERENCES "user", provider_id text NOT NULL, account_id text NOT NULL);
CREATE TABLE family_access (owner_user_id uuid NOT NULL, family_user_id uuid NOT NULL,
  is_active boolean NOT NULL DEFAULT true, access_end_date timestamptz);
CREATE TABLE api_key (id text PRIMARY KEY, name text, key text NOT NULL, reference_id uuid NOT NULL REFERENCES "user",
  metadata text, created_at timestamptz DEFAULT now(), updated_at timestamptz DEFAULT now(), expires_at timestamptz,
  last_used_at timestamptz, start text, prefix text, refill_interval integer, refill_amount integer,
  last_refill_at timestamptz, enabled boolean DEFAULT true, rate_limit_enabled boolean DEFAULT true,
  rate_limit_time_window integer DEFAULT 60000, rate_limit_max integer DEFAULT 100, request_count integer DEFAULT 0,
  remaining integer, last_request timestamptz, permissions text, config_id text);
INSERT INTO "user"(id, email, role, banned)
SELECT ('00000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid, name || '@exemple.test', role, banned
FROM (VALUES (1,'alice','user',false), (2,'bob','user',false), (3,'aidant','user',false), (4,'chef','admin',false),
  (5,'proprietaire','user',false), (6,'banni','user',true), (7,'double','user',false), (8,'jumeau1','user',false),
  (9,'jumeau2','user',false), (10,'local','user',false), (11,'court','user',false)) v(n, name, role, banned);
INSERT INTO account SELECT id, 'authentik', encode(sha256(convert_to(email, 'UTF8')), 'hex') FROM "user"
  WHERE email !~ '^(jumeau|local|court)';
INSERT INTO account SELECT id, 'authentik', repeat('a', 64) FROM "user" WHERE email ~ '^jumeau';
INSERT INTO account SELECT id, 'authentik', repeat('b', 64) FROM "user" WHERE email ~ '^double';
INSERT INTO account SELECT id, 'authentik', 'court' FROM "user" WHERE email ~ '^court';
INSERT INTO account SELECT id, 'credential', id::text FROM "user" WHERE email ~ '^local';
INSERT INTO family_access SELECT a.id, b.id, true, NULL FROM "user" a, "user" b
  WHERE a.email ~ '^bob' AND b.email ~ '^aidant';
INSERT INTO api_key (id, name, key, reference_id, permissions)
  SELECT 'cree-par-la-personne', 'montre', 'empreinte-personnelle', id, NULL FROM "user" WHERE email ~ '^alice';
SQL

seed="$(printf 'S%.0s' {1..48})"
job() { # <graine> <e-mail administrateur>
  ASSISTANT_KEY_SEED="$1" ADMIN_EMAIL="$2" "$bindir/psql" -X -q -tA -h "$work" -U postgres -d postgres -f "$work/assistant-keys.sql"
}
rows() { sql -c "SELECT u.email || ' ' || k.key || ' ' || k.permissions || ' ' || k.enabled FROM api_key k JOIN \"user\" u ON u.id = k.reference_id WHERE k.id LIKE 'assistant-lecture-%' ORDER BY 1"; }
want() { # <graine> <personne...> : la ligne que SparkyFitness attend pour la valeur de la passerelle
  python3 - "$@" <<'PY'
import base64, hashlib, sys
for name in sys.argv[2:]:
    sub = hashlib.sha256(f"{name}@exemple.test".encode()).hexdigest()
    value = "sfassistant_" + hashlib.sha256(f"{sys.argv[1]}:sparkyfitness:{sub}".encode()).hexdigest()
    stored = base64.urlsafe_b64encode(hashlib.sha256(value.encode()).digest()).decode().rstrip("=")
    print(f'{name}@exemple.test {stored} {{"sparky":["read"]}} true')
PY
}
admin=Proprietaire@exemple.test

for absent in "" absent "$(printf 'x%.0s' {1..31})"; do
  job "$absent" "$admin" >/dev/null
  [ -z "$(rows)" ] || fail "acces inscrit sans graine"
done
job "$seed" "" >/dev/null
[ -z "$(rows)" ] || fail "acces inscrit sans e-mail administrateur"
job "$seed" "$admin" >/dev/null
[ "$(rows)" = "$(want "$seed" alice bob)" ] || fail "comptes ou empreintes inattendus : $(rows | cut -d' ' -f1 | tr '\n' ' ')"
before="$(sql -c "SELECT max(updated_at) FROM api_key")"
job "$seed" "$admin" >/dev/null
[ "$(sql -c "SELECT max(updated_at) FROM api_key")" = "$before" ] || fail "ligne reecrite sans raison"

sql -c "UPDATE api_key SET enabled = false, permissions = NULL FROM \"user\" u WHERE u.id = reference_id AND u.email ~ '^bob' AND api_key.id LIKE 'assistant-%'"
seed="$(printf 'R%.0s' {1..48})" # rotation
job "$seed" "$admin" >/dev/null
[ "$(rows)" = "$(want "$seed" alice bob | sed '/^bob/s/true$/false/')" ] || fail "rotation, permission ou coupure par la personne"

sql -c "INSERT INTO family_access SELECT a.id, b.id, true, now() + interval '1 day' FROM \"user\" a, \"user\" b WHERE a.email ~ '^bob' AND b.email ~ '^alice'"
job "$seed" "$admin" >/dev/null
[ "$(rows | cut -d' ' -f1)" = bob@exemple.test ] || fail "acces conserve malgre un partage recu"
sql -c "UPDATE family_access SET access_end_date = now() - interval '1 day' FROM \"user\" u WHERE u.id = family_user_id AND u.email ~ '^alice'"
job "$seed" "$admin" >/dev/null
[ "$(rows | wc -l)" = 2 ] || fail "partage expire"
sql -c "UPDATE \"user\" SET role = 'admin' WHERE email ~ '^(alice|bob)'"
job "$seed" "$admin" >/dev/null
[ -z "$(rows)" ] || fail "acces d'un administrateur conserve"
[ "$(sql -c "SELECT id || ' ' || key FROM api_key")" = "cree-par-la-personne empreinte-personnelle" ] ||
  fail "ligne de la personne modifiee"

# Le lien Authentik disparait, passe a un autre compte, ou deux comptes l'echangent : l'ancienne ligne est retiree.
sql -c "UPDATE \"user\" SET role = 'user' WHERE email ~ '^(alice|bob)'"
sql -c "DELETE FROM family_access WHERE family_user_id IN (SELECT id FROM \"user\" WHERE email ~ '^alice')"
job "$seed" "$admin" >/dev/null
[ "$(rows)" = "$(want "$seed" alice bob)" ] || fail "reprise"
sql -c "UPDATE account SET user_id = (SELECT id FROM \"user\" WHERE email ~ '^local') WHERE user_id = (SELECT id FROM \"user\" WHERE email ~ '^bob')"
job "$seed" "$admin" >/dev/null
moved="$(want "$seed" bob | sed 's/^bob/local/')"
[ "$(rows)" = "$(printf '%s\n%s' "$(want "$seed" alice)" "$moved")" ] || fail "lien passe a un autre compte : $(rows | cut -d' ' -f1 | tr '\n' ' ')"
sql <<'SQL'
UPDATE account a SET user_id = b.user_id FROM account b
WHERE a.provider_id = 'authentik' AND b.provider_id = 'authentik' AND a.user_id <> b.user_id
  AND a.user_id IN (SELECT id FROM "user" WHERE email ~ '^(alice|local)') AND b.user_id IN (SELECT id FROM "user" WHERE email ~ '^(alice|local)');
SQL
job "$seed" "$admin" >/dev/null
[ "$(rows)" = "$(printf '%s\n%s' "$(want "$seed" bob | sed 's/^bob/alice/')" "$(want "$seed" alice | sed 's/^alice/local/')")" ] || fail "liens echanges"
sql -c "DELETE FROM account WHERE user_id = (SELECT id FROM \"user\" WHERE email ~ '^local') AND provider_id = 'authentik'"
# Un compte qui echoue n'arrete pas les autres, et la tache le signale.
sql <<'SQL'
UPDATE account SET account_id = encode(sha256(convert_to('nouveau', 'UTF8')), 'hex')
WHERE provider_id = 'authentik' AND user_id IN (SELECT id FROM "user" WHERE email ~ '^alice');
INSERT INTO account SELECT id, 'authentik', encode(sha256(convert_to('bob@exemple.test', 'UTF8')), 'hex') FROM "user" WHERE email ~ '^bob';
CREATE FUNCTION refuse() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN
  IF NEW.reference_id IN (SELECT id FROM "user" WHERE email ~ '^alice') THEN RAISE EXCEPTION 'refus %', NEW.key; END IF;
  RETURN NEW; END $f$;
CREATE TRIGGER refuse BEFORE INSERT ON api_key FOR EACH ROW EXECUTE FUNCTION refuse();
SQL
if out="$(job "$seed" "$admin" 2>&1)"; then fail "echec d'un compte non signale"; fi
grep -q '1 compte(s) non inscrit(s)' <<<"$out" || fail "message d'echec : $out"
[ "$(rows)" = "$(want "$seed" bob)" ] || fail "echec d'un compte : $(rows | cut -d' ' -f1 | tr '\n' ' ')"
if grep -q "$(want "$seed" bob | cut -d' ' -f2)" <<<"$out"; then fail "empreinte au journal de la tache"; fi
sql -c 'DROP TRIGGER refuse ON api_key'

sql -c 'ALTER TABLE api_key ADD COLUMN nouveaute text'
if out="$(job "$seed" "$admin" 2>&1)"; then fail "schema change accepte"; fi
grep -q 'schéma de api_key changé' <<<"$out" || fail "message de schema : $out"
if grep -qE "$(printf 'S%.0s' {1..48})|$(printf 'R%.0s' {1..48})" "$work/data/server.log"; then fail "graine au journal du serveur"; fi
echo "SPARKYFITNESS_ASSISTANT=PASS"
