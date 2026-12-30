#!/usr/bin/env bash
# k8s/applications/catalog/sure/assistant.yaml : le SQL du manifeste, joué sur un PostgreSQL jetable (socket Unix, aucun
# port), droits posés par le propriétaire (`sure`) et inscription sous le rôle borné `sure_assistant`.
# La ligne inscrite est celle que Sure 0.7.5-hotfix.3 attend pour la clé que la passerelle calcule (display_key = sha256 de
# graine:sure:sujet, 64 caractères hexadécimaux, portée read_write, source web) ; jamais un compte sans lien, au lien
# ambigu ou inactif ; une clé supprimée ou révoquée par la personne n'est jamais recréée ; rien sans graine, rien au
# journal du serveur ; arrêt si le schéma change, si `public` est ouvert ou si display_key est chiffré.
# Prérequis : binaires serveur PostgreSQL (PG_BINDIR, sinon pg_config, sinon /usr/lib/postgresql). Absents = FAIL.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
dir=k8s/applications/catalog/sure
fail() {
  echo "SURE_ASSISTANT=FAIL $*" >&2
  exit 1
}

grep -q 'image: ghcr.io/we-promise/sure:0\.7\.5-hotfix\.3@' "$dir/workloads.yaml" ||
  fail "version de Sure changee : relire api_keys, oidc_identities et le stockage de display_key"
grep -qF "'sha256.encode(\"\${SURE_ASSISTANT_SEED:-absent}:sure:\" + jwt.sub)'" \
  k8s/applications/platform/mcp-gateway/config.yaml || fail "calcul de la passerelle different"
for f in apps-sure.yaml apps-mcp-gateway.yaml; do
  grep -q 'sub_mode: hashed_user_id' "k8s/infrastructure/auth/authentik/extra/blueprints/$f" || fail "sub_mode de $f"
done

python3 - "$dir" k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml <<'PY' || fail "manifestes"
import re, sys, yaml

docs = [d for f in ("assistant.yaml", "database.yaml") for d in yaml.safe_load_all(open(f"{sys.argv[1]}/{f}")) if d]
docs += [d for d in yaml.safe_load_all(open(sys.argv[2])) if d]
by = {(d["kind"], d["metadata"]["name"]): d for d in docs}
TACHES = {"sure-assistant", "sure-assistant-grants"}
out = []
role = by["Cluster", "sure-postgresql"]["spec"]["managed"]["roles"]
if [(r["name"], r.get("superuser"), r.get("createdb"), r.get("createrole"), r.get("bypassrls", False), r.get("inRoles", [])) for r in role] \
        != [("sure_assistant", False, False, False, False, [])]:
    out.append("role trop puissant")
sql = re.sub(r"--[^\n]*", "", by["ConfigMap", "sure-assistant"]["data"]["grants.sql"])
for stmt in (" ".join(x.split()) for x in sql.split(";")):
    if re.match(r"GRANT ", stmt) and "sure_assistant" in stmt and stmt not in (
            "GRANT CONNECT ON DATABASE sure TO sure_assistant", "GRANT USAGE ON SCHEMA mes_applications TO sure_assistant",
            "GRANT EXECUTE ON FUNCTION mes_applications.synchroniser(text) TO sure_assistant"):
        out.append(f"droit direct : {stmt}")
spec = by["CiliumNetworkPolicy", "sure-assistant"]["spec"]
if spec.get("ingress") != [{}] or spec.get("ingressDeny") or set(spec["endpointSelector"]["matchExpressions"][0]["values"]) != TACHES:
    out.append("entree reseau ouverte")
if [(sorted(e), [p["port"] for t in e["toPorts"] for p in t["ports"]]) for e in spec["egress"]] \
        != [(["toEndpoints", "toPorts"], ["53", "53"]), (["toEndpoints", "toPorts"], ["5432"])]:
    out.append("sortie reseau elargie")
pods = [by["Job", "sure-assistant-grants"]["spec"]["template"], by["CronJob", "sure-assistant"]["spec"]["jobTemplate"]["spec"]["template"]]
for pod in pods:
    env = {e["name"]: e.get("value") for c in pod["spec"]["containers"] for e in c["env"]}
    if env.get("PGSSLMODE") != "verify-full" or env.get("PGSSLROOTCERT") != "/ca/ca.crt":
        out.append(f"TLS non verifie : {env.get('PGSSLMODE')}")
exclus = [v for e in by["CiliumClusterwideNetworkPolicy", "clusterwide-dns-kubeapi"]["spec"]["endpointSelector"]["matchExpressions"]
          if e["key"] == "k8s:app.kubernetes.io/name" and e["operator"] == "NotIn" for v in e["values"]]
if not TACHES <= set(exclus) or {p["metadata"]["labels"]["app.kubernetes.io/name"] for p in pods} != TACHES:
    out.append("sortie clusterwide heritee (DNS *, API Kubernetes, 10.0.0.0/8)")
if out:
    sys.exit("; ".join(out))
PY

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
work="$(mktemp -d /tmp/sure.XXXXXX)"
as_pg=()
if [ "$(id -u)" = 0 ]; then
  as_pg=(setpriv --reuid=nobody --regid=nogroup --clear-groups)
  chown nobody:nogroup "$work"
fi
pg() { (cd "$work" && ${as_pg[@]+"${as_pg[@]}"} "$@"); }
trap 'pg "$bindir/pg_ctl" -D "$work/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
pg "$bindir/initdb" -D "$work/data" -U postgres -A trust --no-sync >/dev/null 2>&1 || fail "reason=initdb"
# log_statement=all : le journal du serveur ne doit montrer ni la graine ni un jeton calculé dans le texte.
pg "$bindir/pg_ctl" -D "$work/data" -w -l "$work/data/server.log" \
  -o "-k $work -c listen_addresses= -c fsync=off -c log_statement=all -c log_parameter_max_length=0" start >/dev/null
as() { # <rôle> <arguments psql...>
  local role=$1
  shift
  "$bindir/psql" -X -q -tA -h "$work" -U "$role" -d sure "$@"
}
sql() { as sure -v ON_ERROR_STOP=1 "$@"; }
"$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$work" -U postgres -d postgres \
  -c 'CREATE ROLE sure LOGIN' -c 'CREATE ROLE sure_assistant LOGIN' -c 'CREATE DATABASE sure OWNER sure'

python3 - "$dir/assistant.yaml" "$work" <<'PY'
import sys, yaml
data = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d["kind"] == "ConfigMap")["data"]
for name in ("grants.sql", "provision.sql"):
    open(f"{sys.argv[2]}/{name}", "w").write(data[name])
PY

# Tables telles que le schéma de Sure 0.7.5-hotfix.3 les déclare (db/schema.rb), pour les colonnes lues et écrites ici.
sql <<'SQL'
CREATE TABLE users (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), email varchar UNIQUE, family_id uuid NOT NULL DEFAULT gen_random_uuid(),
  role varchar NOT NULL DEFAULT 'member', active boolean NOT NULL DEFAULT true);
CREATE TABLE oidc_identities (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
  provider varchar NOT NULL, uid varchar NOT NULL, issuer varchar, UNIQUE (provider, uid));
CREATE TABLE api_keys (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), created_at timestamp NOT NULL DEFAULT now(), display_key varchar NOT NULL UNIQUE,
  expires_at timestamp, last_used_at timestamp, name varchar, revoked_at timestamp, scopes json, source varchar DEFAULT 'web',
  updated_at timestamp NOT NULL DEFAULT now(), user_id uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE);
CREATE TABLE accounts (id uuid PRIMARY KEY, name text);
INSERT INTO users (email, role, active)
SELECT n || '@exemple.test', CASE WHEN n = 'chef' THEN 'super_admin' ELSE 'member' END, n <> 'inactif'
FROM unnest(ARRAY['alice', 'bob', 'carol', 'chef', 'inactif', 'local', 'court', 'autre-emetteur', 'double']) AS n;
INSERT INTO oidc_identities (user_id, provider, uid, issuer)
SELECT u.id, 'openid_connect',
  CASE WHEN n = 'court' THEN 'court' ELSE encode(sha256(convert_to(n, 'UTF8')), 'hex') END,
  CASE WHEN n = 'autre-emetteur' THEN 'https://autre.exemple/' ELSE 'https://auth.smadja.dev/application/o/sure/' END
FROM users u, LATERAL (SELECT split_part(u.email, '@', 1) AS n) x WHERE n <> 'local';
INSERT INTO oidc_identities (user_id, provider, uid) SELECT id, 'google', repeat('c', 64) FROM users WHERE email ~ '^double';
INSERT INTO api_keys (display_key, name, scopes, source, user_id)
  SELECT repeat('9', 64), 'Ma cle', '["read"]'::json, 'web', id FROM users WHERE email ~ '^alice';
SQL
grants() { as sure -v ON_ERROR_STOP=1 -f "$work/grants.sql"; }
grants >/dev/null
grants >/dev/null || fail "droits non rejouables"
job() { # <graine>
  ASSISTANT_KEY_SEED="$1" "$bindir/psql" -X -q -v VERBOSITY=terse -h "$work" -U sure_assistant -d sure -f "$work/provision.sql"
}
own="$(sql -c "SELECT id FROM api_keys")"
rows() { sql -c "SELECT split_part(u.email, '@', 1) || ' ' || k.display_key || ' ' || k.scopes::jsonb::text FROM api_keys k JOIN users u ON u.id = k.user_id WHERE k.id <> '$own' AND k.name = 'Assistant (Mes applications)' ORDER BY 1"; }
who() { rows | cut -d' ' -f1 | tr '\n' ' '; }
want() { # <graine> <personne...> : la ligne que Sure attend pour la clé que la passerelle calcule
  python3 - "$@" <<'PY'
import hashlib, sys
for name in sys.argv[2:]:
    sub = hashlib.sha256(name.encode()).hexdigest()
    print(f"{name} {hashlib.sha256(f'{sys.argv[1]}:sure:{sub}'.encode()).hexdigest()} " + '["read_write"]')
PY
}
s1="$(printf 'S%.0s' {1..48})" s2="$(printf 'R%.0s' {1..48})" s3="$(printf 'T%.0s' {1..48})"

for absent in "" absent "$(printf 'x%.0s' {1..31})"; do
  if job "$absent" >/dev/null 2>&1; then fail "tache acceptee sans graine"; fi
  [ -z "$(rows)" ] || fail "cle inscrite sans graine"
done
job "$s1" >/dev/null || fail "inscription"
# chef (administrateur), alice, bob et carol ont un seul lien ; « double » en a deux : aucune clé pour lui.
[ "$(rows)" = "$(want "$s1" alice bob carol chef)" ] || fail "comptes ou empreintes inattendus : $(who)"
[ "$(sql -c "SELECT count(*) FROM api_keys WHERE name = 'Assistant (Mes applications)' AND (source <> 'web' OR expires_at IS NOT NULL OR revoked_at IS NOT NULL)")" = 0 ] || fail "source, echeance ou revocation"
before="$(sql -c 'SELECT string_agg(id::text, chr(44) ORDER BY id) FROM api_keys')"
job "$s1" >/dev/null
[ "$(sql -c 'SELECT string_agg(id::text, chr(44) ORDER BY id) FROM api_keys')" = "$before" ] || fail "ligne reecrite sans raison"
[ "$(sql -c "SELECT id FROM api_keys WHERE id = '$own' AND display_key = repeat('9', 64) AND scopes::jsonb = '[\"read\"]'::jsonb")" = "$own" ] || fail "cle de la personne modifiee"

# Portée élargie ou échéance posée : clé remplacée par la clé attendue (jamais autre chose que read_write sans échéance).
sql -c "UPDATE api_keys SET scopes = '[\"read\"]'::json, expires_at = now() + interval '1 day' FROM users u WHERE u.id = user_id AND u.email ~ '^alice' AND api_keys.id <> '$own'"
job "$s1" >/dev/null
[ "$(rows | grep '^alice')" = "$(want "$s1" alice)" ] || fail "cle alteree conservee : $(rows)"

# bob révoque sa clé, carol la supprime : plus jamais recréées, même après deux changements de graine.
sql -c "UPDATE api_keys SET revoked_at = now() FROM users u WHERE u.id = user_id AND u.email ~ '^bob' AND api_keys.id <> '$own'"
sql -c "DELETE FROM api_keys USING users u WHERE u.id = user_id AND u.email ~ '^carol'"
for s in "$s1" "$s2" "$s3"; do
  job "$s" >/dev/null || fail "tache apres revocation"
  [ "$(who | tr ' ' '\n' | grep -vc '^$')" = 3 ] && [ "$(sql -c "SELECT count(*) FROM api_keys k JOIN users u ON u.id = k.user_id WHERE u.email ~ '^carol'")" = 0 ] ||
    fail "cle supprimee recreee : $(who)"
done
[ "$(rows | grep -E '^(alice|chef)')" = "$(want "$s3" alice chef)" ] || fail "rotation de la graine"
[ "$(sql -c "SELECT count(*) FROM api_keys k JOIN users u ON u.id = k.user_id WHERE u.email ~ '^bob' AND k.revoked_at IS NOT NULL")" = 1 ] || fail "cle revoquee modifiee"

# Le sujet d'un compte change (autre lien) : la clé suit ; compte désactivé : clé retirée ; second lien : clé retirée.
sql -c "UPDATE oidc_identities SET uid = encode(sha256(convert_to('local', 'UTF8')), 'hex') FROM users u WHERE u.id = user_id AND u.email ~ '^chef'"
job "$s3" >/dev/null
[ "$(rows | grep '^chef' | cut -d' ' -f2)" = "$(want "$s3" local | cut -d' ' -f2)" ] || fail "cle du lien deplace"
sql -c "UPDATE users SET active = false WHERE email ~ '^alice'"
job "$s3" >/dev/null
[ "$(rows | grep -c '^alice')" = 0 ] || fail "compte desactive"
sql -c "UPDATE users SET active = true WHERE email ~ '^alice'"
sql -c "INSERT INTO oidc_identities (user_id, provider, uid) SELECT id, 'openid_connect', repeat('d', 64) FROM users WHERE email ~ '^alice'"
job "$s3" >/dev/null
[ "$(rows | grep -c '^alice')" = 0 ] || fail "compte a deux liens"
sql -c "DELETE FROM users WHERE email ~ '^alice'"
job "$s3" >/dev/null || fail "suppression definitive d'un compte"

# Jamais de clé pour : sans lien, sujet court, autre émetteur, compte inactif, deux liens.
for n in local court autre-emetteur inactif double; do
  [ "$(sql -c "SELECT count(*) FROM api_keys k JOIN users u ON u.id = k.user_id WHERE u.email ~ '^$n@'")" = 0 ] || fail "cle pour $n"
done

# Le rôle de la tâche n'a aucun droit sur les tables : il ne crée aucune clé lui-même.
for denied in "INSERT INTO public.api_keys (display_key, user_id) VALUES ('x', gen_random_uuid())" \
  "UPDATE public.api_keys SET scopes = '[\"read_write\"]'::json" 'DELETE FROM public.api_keys' 'TRUNCATE public.api_keys' 'SELECT id FROM api_keys' \
  'SELECT id FROM users' 'SELECT uid FROM oidc_identities' "UPDATE users SET role = 'super_admin'" 'SELECT id FROM accounts' \
  'SELECT * FROM mes_applications.cle_assistant' "INSERT INTO mes_applications.cle_assistant VALUES (gen_random_uuid(), gen_random_uuid(), 'x')" \
  'TRUNCATE mes_applications.cle_assistant' 'DROP TABLE mes_applications.cle_assistant' 'CREATE TABLE public.x (i int)' \
  'CREATE TABLE mes_applications.x (i int)' "SELECT * FROM mes_applications.eligibles('graine-quelconque')" 'SET ROLE sure' \
  "CREATE OR REPLACE FUNCTION mes_applications.synchroniser(seed text) RETURNS integer LANGUAGE sql AS 'SELECT 0'"; do
  if as sure_assistant -v ON_ERROR_STOP=1 -c "$denied" >/dev/null 2>&1; then fail "droit en trop : $denied"; fi
done
[ "$(sql -c "SELECT count(*) FROM information_schema.role_table_grants WHERE grantee IN ('sure_assistant', 'PUBLIC') AND table_schema IN ('public', 'mes_applications')")" = 0 ] ||
  fail "droit de table accorde"
[ "$(sql -c "SELECT string_agg(p.proname || '(' || pg_get_function_arguments(p.oid) || ') ' || p.prosecdef::text || ' ' || array_to_string(p.proconfig, ';'), ' | ')
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'mes_applications' AND has_function_privilege('sure_assistant', p.oid, 'EXECUTE')")" \
  = 'synchroniser(seed text) true search_path=pg_catalog, pg_temp;lock_timeout=10s' ] || fail "fonctions executables differentes"
# Objets temporaires du même nom et graine piégée : les tables publiques restent les seules touchées.
count="$(sql -c 'SELECT count(*) FROM api_keys')"
as sure_assistant -v ON_ERROR_STOP=1 -c "CREATE TEMP TABLE users (id uuid, active boolean)" -c "CREATE TEMP TABLE api_keys (id uuid)" \
  -c "SELECT mes_applications.synchroniser(repeat('T', 48))" >/dev/null || fail "objets temporaires"
[ "$(sql -c 'SELECT count(*) FROM api_keys')" = "$count" ] || fail "objets temporaires pris pour les tables"
job "x'); DELETE FROM api_keys; --$(printf 'y%.0s' {1..40})" >/dev/null || fail "graine avec apostrophe"
[ "$(sql -c 'SELECT count(*) FROM api_keys')" = "$count" ] || fail "graine interpretee"

# `public` ouvert (restauration d'une sauvegarde de base) : rien n'est écrit tant que les droits ne sont pas reposés.
sql -c 'GRANT CREATE ON SCHEMA public TO PUBLIC'
if out="$(job "$s3" 2>&1)"; then fail "ecriture avec un schema public ouvert"; fi
grep -q 'schéma public ouvert' <<<"$out" || fail "message apres restauration : $out"
grants >/dev/null 2>&1 || fail "droits apres restauration"
job "$s3" >/dev/null || fail "tache apres restauration"

# Chiffrement Active Record de display_key (valeur chiffrée dans la table) : rien n'est écrit.
sql -c "INSERT INTO api_keys (display_key, name, scopes, user_id) SELECT '{\"p\":\"abc\",\"h\":{}}', 'chiffree', '[\"read\"]'::json, id FROM users WHERE email ~ '^bob'"
sql -c "DELETE FROM api_keys k USING users u WHERE u.id = k.user_id AND u.email ~ '^carol' AND k.name = 'Assistant (Mes applications)'"
snapshot="$(sql -c 'SELECT count(*) FROM api_keys')"
if out="$(job "$s3" 2>&1)"; then fail "display_key chiffre accepte"; fi
grep -q 'display_key chiffré' <<<"$out" || fail "message de chiffrement : $out"
[ "$(sql -c 'SELECT count(*) FROM api_keys')" = "$snapshot" ] || fail "ecriture malgre un display_key chiffre"
sql -c "DELETE FROM api_keys WHERE name = 'chiffree'"

# Schéma inattendu : rien n'est écrit, la tâche échoue.
for change in 'ALTER TABLE api_keys ADD COLUMN extra int|ALTER TABLE api_keys DROP COLUMN extra|api_keys' \
  'ALTER TABLE users RENAME active TO parti|ALTER TABLE users RENAME parti TO active|users'; do
  IFS='|' read -r break restore table <<<"$change"
  sql -c "$break"
  snapshot="$(sql -c 'SELECT count(*) FROM api_keys')"
  if out="$(job "$s3" 2>&1)"; then fail "schema change accepte ($table)"; fi
  grep -q "schéma de $table changé" <<<"$out" || fail "message de schema : $out"
  [ "$(sql -c 'SELECT count(*) FROM api_keys')" = "$snapshot" ] || fail "ecriture malgre un schema inattendu"
  sql -c "$restore"
done
if grep -qE "$s1|$s2|$s3" "$work/data/server.log"; then fail "graine au journal du serveur"; fi
echo "SURE_ASSISTANT=PASS"
