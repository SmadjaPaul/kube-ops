#!/usr/bin/env bash
# assistant.yaml (Immich) : le SQL du manifeste, joué sur un PostgreSQL jetable (socket Unix, aucun port), droits posés
# par le propriétaire (`immich`) et inscription sous le rôle borné `immich_assistant`.
# La ligne inscrite est celle qu'Immich 4.0 attend pour la clé que la passerelle calcule, avec trois lectures, pour un
# administrateur comme pour un autre, jamais « all » ; jamais un compte sans lien ou au lien ambigu ; une clé supprimée ou renouvelée par la personne n'est jamais
# recréée ni réécrite ; rien sans graine, rien au journal du serveur ; arrêt si le schéma change ; la sauvegarde de base
# d'Immich reste possible. Échoue si la version mineure d'Immich change : relire alors photos-assistant.md.
# Prérequis : binaires serveur PostgreSQL (PG_BINDIR, sinon pg_config, sinon /usr/lib/postgresql). Absents = FAIL.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
dir=k8s/applications/media/immich
fail() {
  echo "IMMICH_ASSISTANT=FAIL $*" >&2
  exit 1
}

grep -q 'image: ghcr.io/immich-app/immich-server:v4\.0\.' "$dir/immich-server/statefulset.yaml" ||
  fail "version d'Immich changee : relire api_key, le hachage de la cle, les permissions, les recherches et la sauvegarde"
grep -qF "'sha256.encode(\"\${IMMICH_ASSISTANT_SEED:-absent}:immich:\" + jwt.sub)'" \
  k8s/applications/platform/mcp-gateway/config.yaml || fail "calcul de la passerelle different"
grep -qF "'sha256.encode(\"\${IMMICH_ASSISTANT_SEED:-absent}:immich-album:\" + jwt.sub)'" \
  k8s/applications/platform/mcp-gateway/config.yaml || fail "calcul de la passerelle different (albums)"
grep -qF "'sha256.encode(\"\${IMMICH_ASSISTANT_SEED:-absent}:immich-edition:\" + jwt.sub)'" \
  k8s/applications/platform/mcp-gateway/config.yaml || fail "calcul de la passerelle different (edition)"
# Le jeton de lecture des personnes doit être de type `api` : un jeton `app_password` ne s'authentifie pas auprès de l'API (403).
grep -qE '^ +intent: api$' k8s/infrastructure/auth/authentik/extra/blueprints/identity-accueil-lecture.yaml ||
  fail "jeton accueil-lecture : intent api exige (app_password donne 403)"
if grep -q 'intent: app_password' k8s/infrastructure/auth/authentik/extra/blueprints/identity-accueil-lecture.yaml; then
  fail "jeton accueil-lecture en app_password"
fi
for f in apps-immich.yaml apps-mcp-gateway.yaml; do
  grep -q 'sub_mode: hashed_user_id' "k8s/infrastructure/auth/authentik/extra/blueprints/$f" || fail "sub_mode de $f"
done

python3 - "$dir" k8s/infrastructure/network/policies/clusterwide/allow-cluster-essentials.yaml <<'PY' || fail "manifestes"
import copy, re, sys, yaml

docs = [d for f in ("assistant.yaml", "immich-server/database.yaml") for d in yaml.safe_load_all(open(f"{sys.argv[1]}/{f}")) if d]
docs += [d for d in yaml.safe_load_all(open(sys.argv[2])) if d]
TACHES = {"immich-assistant", "immich-assistant-grants"}


def ecarts(docs):
    by = {(d["kind"], d["metadata"]["name"]): d for d in docs}
    out = []
    role = by["Cluster", "immich-postgresql"]["spec"]["managed"]["roles"]
    if [(r["name"], r.get("superuser"), r.get("createdb"), r.get("createrole"), r.get("bypassrls", False), r.get("inRoles", [])) for r in role] \
            != [("immich_assistant", False, False, False, False, [])]:
        out.append("role trop puissant")
    sql = re.sub(r"--[^\n]*", "", by["ConfigMap", "immich-assistant"]["data"]["grants.sql"])
    for stmt in (" ".join(x.split()) for x in sql.split(";")):
        if re.match(r"GRANT ", stmt) and "immich_assistant" in stmt and stmt not in (
                "GRANT CONNECT ON DATABASE immich TO immich_assistant", "GRANT USAGE ON SCHEMA mes_applications TO immich_assistant",
                "GRANT EXECUTE ON FUNCTION mes_applications.synchroniser(text) TO immich_assistant",
                "GRANT EXECUTE ON FUNCTION mes_applications.accueillir(text) TO immich_assistant"):
            out.append(f"droit direct : {stmt}")
    if re.findall(r"ARRAY\[('[^\]]*)\]::character varying\[\]", sql) != ["'album.read', 'asset.read', 'person.read'", "'album.create'", "'asset.read', 'album.read', 'person.read', 'asset.update', 'album.create', 'album.update', 'albumAsset.create'"]:
        out.append("droits de cle differents")
    for stmt in re.findall(r"GRANT [^;]*(?:api_key|\"user\"|TRUNCATE)[^;]*;", sql):
        out.append(f"droit sur une table d'Immich : {stmt}")
    spec = by["CiliumNetworkPolicy", "immich-assistant"]["spec"]
    if spec.get("ingress") != [{}] or spec.get("ingressDeny") or set(spec["endpointSelector"]["matchExpressions"][0]["values"]) != TACHES:
        out.append("entree reseau ouverte")
    if [(sorted(e), [p["port"] for t in e["toPorts"] for p in t["ports"]]) for e in spec["egress"]] \
            != [(["toEndpoints", "toPorts"], ["53", "53"]), (["toEndpoints", "toPorts"], ["5432"]), (["toEndpoints", "toPorts"], ["9000"])]:
        out.append("sortie reseau elargie")
    pods = [by["Job", "immich-assistant-grants"]["spec"]["template"], by["CronJob", "immich-assistant"]["spec"]["jobTemplate"]["spec"]["template"]]
    for pod in pods:
        env = {e["name"]: e.get("value") for c in pod["spec"]["containers"] for e in c["env"]}
        if env.get("PGSSLMODE") != "verify-full" or env.get("PGSSLROOTCERT") != "/ca/ca.crt":
            out.append(f"TLS non verifie : {env.get('PGSSLMODE')}")
    exclus = [v for e in by["CiliumClusterwideNetworkPolicy", "clusterwide-dns-kubeapi"]["spec"]["endpointSelector"]["matchExpressions"]
              if e["key"] == "k8s:app.kubernetes.io/name" and e["operator"] == "NotIn" for v in e["values"]]
    if not TACHES <= set(exclus) or {p["metadata"]["labels"]["app.kubernetes.io/name"] for p in pods} != TACHES:
        out.append("sortie clusterwide heritee (DNS *, API Kubernetes, 10.0.0.0/8)")
    return out


def derive(change):
    d = copy.deepcopy(docs)
    change({(x["kind"], x["metadata"]["name"]): x for x in d})
    return ecarts(d)


def grant(line):
    def change(by):
        data = by["ConfigMap", "immich-assistant"]["data"]
        data["grants.sql"] = data["grants.sql"].replace("COMMIT;", line + "\nCOMMIT;")
    return change


def droit_all(by):
    data = by["ConfigMap", "immich-assistant"]["data"]
    data["grants.sql"] = data["grants.sql"].replace("ARRAY['album.create']", "ARRAY['all']")


role = lambda by: by["Cluster", "immich-postgresql"]["spec"]["managed"]["roles"][0]
env = lambda by: by["CronJob", "immich-assistant"]["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]
for label, change in (
        ("droit all", droit_all),
        ("superuser", lambda by: role(by).update(superuser=True)),
        ("insert api_key", grant("GRANT INSERT ON public.api_key TO immich_assistant;")),
        ("truncate api_key", grant("GRANT TRUNCATE ON public.api_key TO immich_assistant;")),
        ("colonne", grant("GRANT SELECT (id) ON public.\"user\" TO immich_assistant;")),
        ("entree ouverte", lambda by: by["CiliumNetworkPolicy", "immich-assistant"]["spec"].update(ingress=[{"fromEntities": ["all"]}])),
        ("sslmode=disable", lambda by: [e.update(value="disable") for e in env(by) if e["name"] == "PGSSLMODE"]),
        ("clusterwide", lambda by: by["CiliumClusterwideNetworkPolicy", "clusterwide-dns-kubeapi"]["spec"]["endpointSelector"]
         ["matchExpressions"][0]["values"].remove("immich-assistant"))):
    if not derive(change):
        sys.exit(f"essai negatif accepte : {label}")
if ecarts(docs):
    sys.exit("; ".join(ecarts(docs)))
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
work="$(mktemp -d /tmp/photos.XXXXXX)"
as_pg=()
if [ "$(id -u)" = 0 ]; then
  as_pg=(setpriv --reuid=nobody --regid=nogroup --clear-groups)
  chown nobody:nogroup "$work"
fi
pg() { (cd "$work" && ${as_pg[@]+"${as_pg[@]}"} "$@"); }
trap 'pg "$bindir/pg_ctl" -D "$work/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
pg "$bindir/initdb" -D "$work/data" -U postgres -A trust --no-sync >/dev/null 2>&1 || fail "reason=initdb"
# log_statement=all : le journal du serveur ne doit montrer ni la graine ni une cle calculee dans le texte.
pg "$bindir/pg_ctl" -D "$work/data" -w -l "$work/data/server.log" \
  -o "-k $work -c listen_addresses= -c fsync=off -c log_statement=all -c log_parameter_max_length=0" start >/dev/null
as() { # <rôle> <arguments psql...>
  local role=$1
  shift
  "$bindir/psql" -X -q -tA -h "$work" -U "$role" -d immich "$@"
}
sql() { as immich -v ON_ERROR_STOP=1 "$@"; }
"$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$work" -U postgres -d postgres \
  -c 'CREATE ROLE immich LOGIN' -c 'CREATE ROLE immich_assistant LOGIN' -c 'CREATE DATABASE immich OWNER immich'

python3 - "$dir/assistant.yaml" "$work" <<'PY'
import sys, yaml
data = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d["kind"] == "ConfigMap")["data"]
for name in ("grants.sql", "provision.sql"):
    open(f"{sys.argv[2]}/{name}", "w").write(data[name])
PY

# Tables, fonctions et déclencheurs tels que le code d'Immich 3.4.3 les déclare (schemaFromCode), pour la partie lue ici.
sql <<'SQL'
CREATE FUNCTION immich_uuid_v7(p_timestamp timestamp with time zone DEFAULT clock_timestamp()) RETURNS uuid LANGUAGE sql VOLATILE AS $$
  SELECT encode(set_bit(set_bit(overlay(uuid_send(gen_random_uuid())
    placing substring(int8send(floor(extract(epoch from p_timestamp) * 1000)::bigint) from 3) from 1 for 6), 52, 1), 53, 1), 'hex')::uuid $$;
CREATE FUNCTION updated_at() RETURNS trigger LANGUAGE plpgsql AS $$ DECLARE clock_timestamp TIMESTAMP := clock_timestamp();
BEGIN new."updatedAt" = clock_timestamp; new."updateId" = immich_uuid_v7(clock_timestamp); RETURN new; END $$;
CREATE TABLE "cluster_group" ("id" uuid PRIMARY KEY DEFAULT gen_random_uuid(), "name" character varying,
  "createdAt" timestamp with time zone NOT NULL DEFAULT now(), "updatedAt" timestamp with time zone NOT NULL DEFAULT now(),
  "updateId" uuid NOT NULL DEFAULT immich_uuid_v7());
CREATE TABLE "user" ("id" uuid PRIMARY KEY DEFAULT gen_random_uuid(), "email" character varying NOT NULL UNIQUE,
  "clusterGroupId" uuid NOT NULL REFERENCES "cluster_group" ("id") ON UPDATE CASCADE,
  "name" character varying NOT NULL DEFAULT '',
  "password" character varying, "isAdmin" boolean NOT NULL DEFAULT false, "deletedAt" timestamp with time zone,
  "oauthId" character varying, "updatedAt" timestamp with time zone NOT NULL DEFAULT now(),
  "updateId" uuid NOT NULL DEFAULT immich_uuid_v7());
CREATE TABLE "api_key" ("id" uuid PRIMARY KEY DEFAULT gen_random_uuid(), "name" character varying NOT NULL, "key" bytea NOT NULL,
  "userId" uuid NOT NULL REFERENCES "user" ("id") ON UPDATE CASCADE ON DELETE CASCADE,
  "createdAt" timestamp with time zone NOT NULL DEFAULT now(), "updatedAt" timestamp with time zone NOT NULL DEFAULT now(),
  "permissions" character varying[] NOT NULL, "updateId" uuid NOT NULL DEFAULT immich_uuid_v7());
CREATE TRIGGER "api_key_updatedAt" BEFORE UPDATE ON "api_key" FOR EACH ROW EXECUTE FUNCTION updated_at();
CREATE TABLE "asset" ("id" uuid PRIMARY KEY);
INSERT INTO "cluster_group" DEFAULT VALUES;
INSERT INTO "user"("email", "isAdmin", "deletedAt", "oauthId", "clusterGroupId")
SELECT name || '@exemple.test', name = 'chef', CASE WHEN name = 'parti' THEN now() END,
  CASE WHEN name = 'local' THEN NULL WHEN name ~ '^jumeau' THEN repeat('a', 64) WHEN name = 'court' THEN 'court'
    ELSE encode(sha256(convert_to(name || '@exemple.test', 'UTF8')), 'hex') END,
  (SELECT id FROM cluster_group LIMIT 1)
FROM unnest(ARRAY['alice', 'bob', 'carol', 'chef', 'parti', 'local', 'court', 'jumeau1', 'jumeau2']) AS name;
INSERT INTO "api_key" ("name", "key", "userId", "permissions")
  SELECT 'Assistant (Mes applications)', sha256('cle-de-la-personne'), id, ARRAY['all'] FROM "user" WHERE email ~ '^alice';
SQL
grants() { as immich -v ON_ERROR_STOP=1 -f "$work/grants.sql"; }
grants >/dev/null
grants >/dev/null || fail "droits non rejouables"
# Base existante : d'abord la fonction d'avant, qui écartait les administrateurs ; la migration est le rejeu de grants.sql.
sed 's/WHERE u."deletedAt" IS NULL AND/WHERE u."isAdmin" IS FALSE AND u."deletedAt" IS NULL AND/' "$work/grants.sql" >"$work/avant.sql"
if cmp -s "$work/avant.sql" "$work/grants.sql"; then fail "fonction d'avant non reconstruite"; fi
as immich -v ON_ERROR_STOP=1 -f "$work/avant.sql" >/dev/null || fail "droits d'avant"
job() { # <graine>
  ASSISTANT_KEY_SEED="$1" "$bindir/psql" -X -q -v VERBOSITY=terse -h "$work" -U immich_assistant -d immich -f "$work/provision.sql"
}
perms='{album.read,asset.read,person.read}'
edperms='{asset.read,album.read,person.read,asset.update,album.create,album.update,albumAsset.create}'
own="$(sql -c "SELECT id FROM api_key")"
rows() { sql -c "SELECT u.email || ' ' || encode(k.key, 'hex') || ' ' || k.permissions::text FROM api_key k JOIN \"user\" u ON u.id = k.\"userId\" WHERE k.id <> '$own' AND k.name = 'Assistant (Mes applications)' ORDER BY 1"; }
who() { rows | cut -d@ -f1 | tr '\n' ' '; }
albums() { sql -c "SELECT u.email || ' ' || encode(k.key, 'hex') || ' ' || k.permissions::text FROM api_key k JOIN \"user\" u ON u.id = k.\"userId\" WHERE k.name = 'Assistant albums (Mes applications)' ORDER BY 1"; }
albumwho() { albums | cut -d@ -f1 | tr '\n' ' '; }
albumkey() { # <graine> <personne> : empreinte de la clé « Mes albums »
  python3 - "$1" "$2" <<'PY'
import hashlib, sys
sub = hashlib.sha256(f"{sys.argv[2]}@exemple.test".encode()).hexdigest()
print(hashlib.sha256(hashlib.sha256(f"{sys.argv[1]}:immich-album:{sub}".encode()).hexdigest().encode()).hexdigest())
PY
}
want() { # <graine> <personne...> : la ligne qu'Immich attend pour la clé que la passerelle calcule
  python3 - "$perms" "$@" <<'PY'
import hashlib, sys
for name in sys.argv[3:]:
    sub = hashlib.sha256(f"{name}@exemple.test".encode()).hexdigest()
    key = hashlib.sha256(f"{sys.argv[2]}:immich:{sub}".encode()).hexdigest()
    print(f"{name}@exemple.test {hashlib.sha256(key.encode()).hexdigest()} {sys.argv[1]}")
PY
}
s1="$(printf 'S%.0s' {1..48})" s2="$(printf 'R%.0s' {1..48})" s3="$(printf 'T%.0s' {1..48})"

for absent in "" absent "$(printf 'x%.0s' {1..31})"; do
  if job "$absent" >/dev/null 2>&1; then fail "tache acceptee sans graine"; fi
  [ -z "$(rows)" ] || fail "cle inscrite sans graine"
done
job "$s1" >/dev/null || fail "inscription"
[ "$(rows)" = "$(want "$s1" alice bob carol)" ] && [ "$(albumwho)" = "alice bob carol " ] || fail "base d'avant : $(who)"
ids() { sql -c "SELECT string_agg(id::text, chr(44) ORDER BY id) FROM api_key WHERE \"userId\" NOT IN (SELECT id FROM \"user\" WHERE \"isAdmin\")"; }
avant="$(ids)"
grants >/dev/null || fail "migration d'une base existante"
job "$s1" >/dev/null || fail "inscription apres migration"
[ "$(ids)" = "$avant" ] || fail "cles des autres comptes reecrites par la migration"
[ "$(rows)" = "$(want "$s1" alice bob carol chef)" ] || fail "comptes ou empreintes inattendus : $(who)"
[ "$(albumwho)" = "alice bob carol chef " ] && [ "$(albums | cut -d' ' -f3 | sort -u)" = '{album.create}' ] &&
  [ "$(albums | grep '^alice' | cut -d' ' -f2)" = "$(albumkey "$s1" alice)" ] || fail "cles d'album inattendues : $(albums)"
before="$(sql -c 'SELECT string_agg(id::text, chr(44) ORDER BY id) FROM api_key')"
job "$s1" >/dev/null
[ "$(sql -c 'SELECT string_agg(id::text, chr(44) ORDER BY id) FROM api_key')" = "$before" ] || fail "ligne reecrite sans raison"

# Administrateur : mêmes droits fixes. Élargie à « all » ou à un droit d'administration, sa clé est ramenée ; jamais « all ».
chefkeys() { sql -c "SELECT string_agg(k.permissions::text, ' ' ORDER BY k.name COLLATE \"C\" DESC) FROM api_key k JOIN \"user\" u ON u.id = k.\"userId\" WHERE u.\"isAdmin\""; }
[ "$(chefkeys)" = "$edperms {album.create} $perms" ] || fail "droits de l'administrateur : $(chefkeys)"
widen() { sql -c "UPDATE api_key k SET permissions = $1 FROM \"user\" u WHERE u.id = k.\"userId\" AND u.\"isAdmin\""; }
widen "k.permissions || ARRAY['all','adminUser.read','apiKey.create']::varchar[]"
job "$s1" >/dev/null
[ "$(chefkeys)" = "$edperms {album.create} $perms" ] || fail "cle d'administrateur elargie conservee : $(chefkeys)"
widen "ARRAY['all']"
job "$s1" >/dev/null
[ "$(chefkeys)" = '{} {} {}' ] || fail "cle d'administrateur « all » conservee : $(chefkeys)"
# Sa suppression vaut révocation, comme pour les autres : plus aucune clé pour lui dans la suite.
sql -c 'DELETE FROM api_key k USING "user" u WHERE u.id = k."userId" AND u."isAdmin"'
job "$s1" >/dev/null
[ -z "$(chefkeys)" ] || fail "cle revoquee par l'administrateur recreee"

# Droits élargis ramenés aux trois lectures, droit retiré par la personne non rendu.
sql -c "UPDATE api_key SET permissions = ARRAY['all','asset.read','asset.download'] FROM \"user\" u WHERE u.id = \"userId\" AND u.email ~ '^alice' AND api_key.id <> '$own'"
job "$s1" >/dev/null
[ "$(rows | grep '^alice' | cut -d' ' -f3)" = '{asset.read}' ] || fail "droits elargis conserves : $(rows)"

# Clé d'album : droits élargis ramenés, clé supprimée jamais recréée, rotation suivie.
sql -c "UPDATE api_key SET permissions = ARRAY['all','album.create','asset.read'] FROM \"user\" u WHERE u.id = \"userId\" AND u.email ~ '^alice' AND api_key.name ~ 'albums'"
job "$s1" >/dev/null
[ "$(albums | grep '^alice' | cut -d' ' -f3)" = '{album.create}' ] || fail "droits d'album elargis conserves : $(albums)"
sql -c "DELETE FROM api_key USING \"user\" u WHERE u.id = \"userId\" AND u.email ~ '^carol' AND api_key.name ~ 'albums'"
job "$s2" >/dev/null
[ "$(albumwho)" = "alice bob " ] || fail "cle d'album revoquee recreee : $(albumwho)"
[ "$(albums | grep '^alice' | cut -d' ' -f2)" = "$(albumkey "$s2" alice)" ] || fail "rotation de la cle d'album"
job "$s1" >/dev/null

# bob supprime sa clé, carol la renouvelle : plus jamais recréée ni réécrite, même après deux changements de graine.
sql -c "DELETE FROM api_key USING \"user\" u WHERE u.id = \"userId\" AND u.email ~ '^bob'"
sql -c "UPDATE api_key SET key = sha256('secret-de-carol') FROM \"user\" u WHERE u.id = \"userId\" AND u.email ~ '^carol'"
carol="$(rows | grep '^carol')"
for s in "$s1" "$s2" "$s3"; do
  job "$s" >/dev/null || fail "tache apres revocation"
  [ "$(who)" = "alice carol " ] || fail "cle revoquee recreee : $(who)"
  [ "$(rows | grep '^carol')" = "$carol" ] || fail "cle renouvelee par la personne reecrite"
done
[ "$(rows | grep '^alice')" = "$(want "$s3" alice | sed 's/{.*}/{asset.read}/')" ] || fail "rotation de la graine"
# bob a coupé la lecture : sans suivi d'album (compte venu avant « Mes albums »), aucune clé d'écriture ne lui est faite.
sql -c "DELETE FROM api_key USING \"user\" u WHERE u.id = \"userId\" AND u.email ~ '^bob' AND api_key.name ~ 'albums'"
sql -c 'DELETE FROM mes_applications.cle_assistant c USING "user" u WHERE c.usage = '"'"'album'"'"' AND u.id = c.user_id AND u.email ~ '"'"'^bob'"'"
job "$s3" >/dev/null
[ "$(albumwho)" = "alice " ] || fail "cle d'album pour qui a coupe la lecture : $(albumwho)"
# Devenir administrateur puis redevenir simple compte : les clés ne bougent pas, la révocation reste.
etat() { sql -c 'SELECT string_agg(id::text || permissions::text, chr(44) ORDER BY id) FROM api_key'; }
before="$(etat)"
for admin in true false; do
  sql -c "UPDATE \"user\" SET \"isAdmin\" = $admin WHERE email ~ '^(alice|bob|carol)'"
  job "$s3" >/dev/null
  [ "$(etat)" = "$before" ] || fail "cle touchee par un passage administrateur=$admin : $(who)"
done
[ "$(who)" = "alice carol " ] || fail "revocation oubliee apres un passage administrateur : $(who)"

# Le lien passe à un autre compte : une seule ligne porte la clé de ce sujet.
sql <<'SQL'
UPDATE "user" SET "oauthId" = NULL WHERE email ~ '^alice';
UPDATE "user" SET "oauthId" = encode(sha256(convert_to('alice@exemple.test', 'UTF8')), 'hex') WHERE email ~ '^local';
SQL
job "$s3" >/dev/null
[ "$(who)" = "carol local " ] || fail "lien passe a un autre compte : $(who)"
[ "$(rows | grep '^local' | cut -d' ' -f2)" = "$(want "$s3" alice | cut -d' ' -f2)" ] || fail "cle du lien deplace"
sql -c 'UPDATE "user" SET "deletedAt" = now() WHERE email ~ '"'"'^local'"'"
job "$s3" >/dev/null
[ "$(who)" = "carol " ] || fail "compte supprime : $(who)"
sql -c 'UPDATE "user" SET "deletedAt" = NULL WHERE email ~ '"'"'^local'"'"
job "$s3" >/dev/null
[ "$(who)" = "carol local " ] || fail "compte rétabli : $(who)"
sql -c 'DELETE FROM "user" WHERE email ~ '"'"'^local'"'"
job "$s3" >/dev/null || fail "suppression definitive d'un compte"
[ "$(sql -c "SELECT id FROM api_key WHERE id = '$own' AND key = sha256('cle-de-la-personne') AND permissions = ARRAY['all']::varchar[]")" = "$own" ] ||
  fail "cle creee par la personne modifiee"

# Le rôle de la tâche n'a aucun droit sur les tables : il ne crée aucune clé lui-même.
chef="$(sql -c "SELECT id FROM \"user\" WHERE email ~ '^chef'")"
for denied in "INSERT INTO public.api_key (name, key, \"userId\", permissions) VALUES ('x', sha256('x'), '$chef', ARRAY['all'])" \
  "UPDATE public.api_key SET permissions = ARRAY['all']" 'DELETE FROM public.api_key' 'TRUNCATE public.api_key' 'SELECT id FROM api_key' \
  'SELECT id FROM "user"' 'UPDATE "user" SET "isAdmin" = false' 'SELECT id FROM asset' 'SELECT * FROM mes_applications.cle_assistant' \
  "INSERT INTO mes_applications.cle_assistant VALUES ('$chef', '$chef', sha256('x'))" 'TRUNCATE mes_applications.cle_assistant' \
  'DROP TABLE mes_applications.cle_assistant' 'CREATE TABLE public.x (i int)' 'CREATE TABLE mes_applications.x (i int)' \
  "SELECT * FROM mes_applications.eligibles('graine-quelconque')" 'SET ROLE immich' \
  "CREATE OR REPLACE FUNCTION mes_applications.synchroniser(seed text) RETURNS integer LANGUAGE sql AS 'SELECT 0'"; do
  if as immich_assistant -v ON_ERROR_STOP=1 -c "$denied" >/dev/null 2>&1; then fail "droit en trop : $denied"; fi
done
[ "$(sql -c "SELECT count(*) FROM information_schema.role_table_grants WHERE grantee IN ('immich_assistant', 'PUBLIC') AND table_schema IN ('public', 'mes_applications')")" = 0 ] ||
  fail "droit de table accorde"
for p in SELECT INSERT UPDATE DELETE TRUNCATE REFERENCES TRIGGER; do
  [ "$(sql -c "SELECT bool_or(has_table_privilege('immich_assistant', t, '$p')) FROM unnest(ARRAY['public.api_key', 'public.\"user\"', 'mes_applications.cle_assistant']) t")" = f ] ||
    fail "droit $p sur une table"
done
# Une seule fonction exécutable, à un seul paramètre : la graine. Ses droits sont fixés.
[ "$(sql -c "SELECT string_agg(p.proname || '(' || pg_get_function_arguments(p.oid) || ') ' || p.prosecdef::text || ' ' || array_to_string(p.proconfig, ';'), ' | ' ORDER BY p.proname)
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'mes_applications' AND has_function_privilege('immich_assistant', p.oid, 'EXECUTE')")" \
  = 'accueillir(liste text) true search_path=pg_catalog, pg_temp;lock_timeout=10s | synchroniser(seed text) true search_path=pg_catalog, pg_temp;lock_timeout=10s' ] || fail "fonctions executables differentes"
# Objets temporaires du même nom et graine piégée : les tables publiques restent les seules touchées, jamais « all ».
keys_before="$(sql -c 'SELECT count(*) FROM api_key')"
as immich_assistant -v ON_ERROR_STOP=1 -c "CREATE TEMP TABLE \"user\" (id uuid, \"oauthId\" text, \"isAdmin\" boolean, \"deletedAt\" timestamptz)" \
  -c "CREATE TEMP TABLE api_key (id uuid)" -c "SELECT mes_applications.synchroniser(repeat('T', 48))" >/dev/null || fail "objets temporaires"
[ "$(sql -c 'SELECT count(*) FROM api_key')" = "$keys_before" ] || fail "objets temporaires pris pour les tables"
job "x'); DELETE FROM api_key; --$(printf 'y%.0s' {1..40})" >/dev/null || fail "graine avec apostrophe"
[ "$(sql -c 'SELECT count(*) FROM api_key')" = "$keys_before" ] || fail "graine interpretee"
[ "$(sql -c "SELECT count(*) FROM api_key k JOIN \"user\" u ON u.id = k.\"userId\" WHERE k.id <> '$own' AND NOT k.permissions <@ CASE WHEN k.name ~ 'albums' THEN ARRAY['album.create']::varchar[] WHEN k.name ~ 'dition' THEN ARRAY['asset.read','album.read','person.read','asset.update','album.create','album.update','albumAsset.create']::varchar[] ELSE ARRAY['album.read','asset.read','person.read']::varchar[] END")" = 0 ] ||
  fail "droit elargi"
job "$s3" >/dev/null

# Sauvegarde de base d'Immich (pg_dump --clean --if-exists, rôle immich) puis sa restauration (schéma public recréé).
"$bindir/pg_dump" -h "$work" -U immich --clean --if-exists immich >"$work/dump.sql" || fail "sauvegarde de base d'Immich cassee"
{
  echo 'DROP SCHEMA public CASCADE; CREATE SCHEMA public; GRANT ALL ON SCHEMA public TO public;'
  cat "$work/dump.sql"
} | as immich -v ON_ERROR_STOP=1 --single-transaction >/dev/null 2>"$work/restore.err" || fail "restauration de base d'Immich cassee : $(tail -3 "$work/restore.err")"
# La restauration rouvre `public` à tous : rien n'est écrit tant que les droits ne sont pas reposés (sync d'Immich).
if out="$(job "$s3" 2>&1)"; then fail "ecriture avec un schema public ouvert"; fi
grep -q 'schéma public ouvert' <<<"$out" || fail "message apres restauration : $out"
grants >/dev/null 2>&1 || fail "droits apres restauration"
if as immich_assistant -v ON_ERROR_STOP=1 -c 'CREATE FUNCTION public.immich_uuid_v7(timestamp) RETURNS uuid LANGUAGE sql AS $$ SELECT NULL::uuid $$' >/dev/null 2>&1; then
  fail "schema public encore ouvert"
fi
job "$s3" >/dev/null || fail "tache apres restauration"
[ "$(who)" = "carol " ] || fail "revocation perdue par la restauration : $(who)"

# Schéma inattendu : rien n'est écrit, la tâche échoue.
sql -c 'UPDATE "user" SET "oauthId" = repeat('"'"'c'"'"', 64) WHERE email ~ '"'"'^alice'"'"
for change in 'ALTER TABLE api_key ADD COLUMN "expiresAt" timestamptz|ALTER TABLE api_key DROP COLUMN "expiresAt"|api_key' \
  'ALTER TABLE "user" RENAME "deletedAt" TO parti|ALTER TABLE "user" RENAME parti TO "deletedAt"|user'; do
  IFS='|' read -r break restore table <<<"$change"
  sql -c "$break"
  snapshot="$(sql -c 'SELECT count(*) FROM api_key')"
  if out="$(job "$s3" 2>&1)"; then fail "schema change accepte ($table)"; fi
  grep -q "schéma de $table changé" <<<"$out" || fail "message de schema : $out"
  [ "$(sql -c 'SELECT count(*) FROM api_key')" = "$snapshot" ] || fail "ecriture malgre un schema inattendu"
  sql -c "$restore"
done

# Course : la personne supprime une clé et en renouvelle une autre pendant que la tâche remplace ces clés. La transaction
# de la personne n'est validée qu'une fois la tâche bloquée sur sa ligne (pg_locks), sinon le test échoue.
sql -c "INSERT INTO \"user\"(email, \"oauthId\", \"clusterGroupId\") SELECT n || '@exemple.test', encode(sha256(convert_to(n || '@exemple.test', 'UTF8')), 'hex'), (SELECT id FROM cluster_group LIMIT 1)
  FROM unnest(ARRAY['course1', 'course2', 'course3']) n"
job "$s3" >/dev/null || fail "inscription avant la course"
sql >/dev/null <<'SQL' &
BEGIN;
DELETE FROM api_key k USING "user" u WHERE u.id = k."userId" AND u.email ~ '^course1' AND k.name = 'Assistant (Mes applications)';
UPDATE api_key k SET key = sha256('cle-renouvelee') FROM "user" u WHERE u.id = k."userId" AND u.email ~ '^course2' AND k.name = 'Assistant (Mes applications)';
SELECT pg_advisory_lock(42);
DO $$ BEGIN
  FOR i IN 1..160 LOOP
    IF EXISTS (SELECT 1 FROM pg_locks WHERE NOT granted) THEN RETURN; END IF;
    PERFORM pg_sleep(0.05);
  END LOOP;
  RAISE EXCEPTION 'la tâche n''a pas croisé la transaction';
END $$;
COMMIT;
SQL
course=$!
for _ in $(seq 100); do
  [ "$(sql -c "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = 42 AND granted")" = 1 ] && break
  sleep 0.05
done
job "$s1" >/dev/null || fail "tache pendant la course"
wait "$course" || fail "course non jouee"
[ "$(rows | grep -c '^course1')" = 0 ] || fail "cle supprimee pendant la tache recreee"
[ "$(rows | grep '^course2' | cut -d' ' -f2)" = "$(sql -c "SELECT encode(sha256('cle-renouvelee'), 'hex')")" ] ||
  fail "cle renouvelee pendant la tache detruite"
[ "$(rows | grep '^course3')" = "$(want "$s1" course3)" ] || fail "cle voisine non remplacee pendant la course"
if grep -qE "$s1|$s2|$s3" "$work/data/server.log"; then fail "graine au journal du serveur"; fi

# Compte d'avance : la liste des personnes d'Authentik (fichier de l'init container) crée les comptes absents, puis la clé.
sed "s#/personnes/personnes.json#$work/personnes.json#" "$work/provision.sql" >"$work/provision-accueil.sql"
jobp() { # <graine> : comme job, avec la liste des personnes du fichier
  ASSISTANT_KEY_SEED="$1" "$bindir/psql" -X -q -v VERBOSITY=terse -h "$work" -U immich_assistant -d immich -f "$work/provision-accueil.sql"
}
uid() { python3 -c "import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())" "$1@exemple.test"; }
liste() { # <nom:type:superuser:actif...> -> JSON de l'API des utilisateurs
  python3 - "$@" <<'PY'
import hashlib, json, sys
out = []
for spec in sys.argv[1:]:
    name, typ, su, act = spec.split(":")
    out.append({"uid": hashlib.sha256(f"{name}@exemple.test".encode()).hexdigest(), "email": f"{name}@Exemple.test", "name": name.title(),
                "type": typ, "is_superuser": su == "1", "is_active": act == "1", "attributes": {"x": "y"}})
print(json.dumps({"pagination": {}, "results": out}))
PY
}
n_users="$(sql -c 'SELECT count(*) FROM "user"')"
liste dana:internal:0:1 eve:internal:1:1 robot:service_account:0:1 fred:internal:0:0 alice:internal:0:1 >"$work/personnes.json"
# Une adresse déjà prise (alice, autre sujet) n'est jamais doublée ; admin, robot et inactif sont ignorés ; dana est créée.
jobp "$s3" >/dev/null || fail "tache avec liste des personnes"
[ "$(sql -c 'SELECT count(*) FROM "user"')" = "$((n_users + 1))" ] || fail "comptes d'avance inattendus"
[ "$(sql -c "SELECT email || ' ' || name || ' ' || \"oauthId\" FROM \"user\" WHERE email ~ '^dana'")" = "dana@exemple.test Dana $(uid dana)" ] || fail "compte de dana"
[ "$(rows | grep '^dana')" = "$(want "$s3" dana)" ] || fail "cle de dana non inscrite par la meme tache"
[ "$(sql -c "SELECT count(*) FROM \"user\" u JOIN cluster_group g ON g.id = u.\"clusterGroupId\" WHERE u.email ~ '^dana' AND NOT EXISTS (SELECT 1 FROM \"user\" o WHERE o.\"clusterGroupId\" = g.id AND o.id <> u.id)")" = 1 ] ||
  fail "dana sans groupe a elle"
[ "$(sql -c 'SELECT count(*) FROM mes_applications.compte_accueil')" = 1 ] || fail "suivi des comptes d'avance"
# Rejeu : rien de plus. Compte supprimé par la personne : jamais recréé.
jobp "$s3" >/dev/null || fail "rejeu des comptes d'avance"
[ "$(sql -c 'SELECT count(*) FROM "user"')" = "$((n_users + 1))" ] || fail "compte d'avance double"
sql -c "DELETE FROM \"user\" WHERE email ~ '^dana'"
jobp "$s3" >/dev/null || fail "tache apres suppression"
[ "$(sql -c 'SELECT count(*) FROM "user" WHERE email ~ '"'"'^dana'"'"'')" = 0 ] || fail "compte supprime recree"
# Liste absente, vide, illisible ou piégée : aucun compte, la tâche réussit.
for contenu in '{}' '' 'pas du json' '{"results": "x"}' "{\"results\": [{\"uid\": \"x'); DROP TABLE api_key; --\", \"email\": \"a@b.c\"}]}"; do
  printf '%s' "$contenu" >"$work/personnes.json"
  jobp "$s3" >/dev/null || fail "tache avec liste invalide : $contenu"
done
rm -f "$work/personnes.json"
jobp "$s3" >/dev/null || fail "tache sans fichier"
[ "$(sql -c 'SELECT count(*) FROM "user"')" = "$n_users" ] || fail "compte cree par une liste invalide"
[ "$(sql -c "SELECT count(*) FROM pg_class WHERE relname = 'api_key'")" = 1 ] || fail "table touchee par une liste piegee"
# Le rôle borné ne lit ni n'écrit la table de suivi.
if as immich_assistant -v ON_ERROR_STOP=1 -c 'SELECT * FROM mes_applications.compte_accueil' >/dev/null 2>&1; then fail "suivi lisible par le role borne"; fi
echo "IMMICH_ASSISTANT=PASS"
