#!/usr/bin/env bash
# Tâche miniflux-assistant (actualites-assistant.md), contre un vrai PostgreSQL : la clé est celle que la passerelle
# calcule, jamais pour un administrateur ni un compte non lié, jamais à la place d'une clé créée par la personne, rien
# sans graine, rien au journal, rôle borné. Échoue si la version de Miniflux change : relire alors api_keys,
# l'authentification et le lien OIDC. Sans binaire PostgreSQL, la partie base est NOT_TESTED.
# MINIFLUX_BIN=/chemin/miniflux : schéma fait par les migrations de Miniflux et lecture par sa vraie API.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo"

python3 - <<'PY'
import glob, hashlib, json, os, pwd, re, shutil, socket, subprocess, tempfile, time, urllib.error, urllib.request, yaml

assert "miniflux:2.3.6@" in open("k8s/applications/catalog/miniflux/deployment.yaml").read(), \
    "version de Miniflux changee : relire api_keys, validateAPIKeyAuth et le lien OIDC"


def docs(path):
    return [d for d in yaml.safe_load_all(open(path)) if d]


app = docs("k8s/applications/catalog/miniflux/assistant.yaml")
script = next(d for d in app if d["kind"] == "ConfigMap")["data"]
job = next(d for d in docs("k8s/infrastructure/database/pg-shared-homelab/miniflux-database.yaml")
           if d["kind"] == "Job" and d["metadata"]["name"].endswith("assistant-grants"))
grants = job["spec"]["template"]["spec"]["containers"][0]["args"][0]
grants = grants.split("<<'SQL'\n", 1)[1].split("\nSQL", 1)[0]

gateway = open("k8s/applications/platform/mcp-gateway/config.yaml").read()
assert """'sha256.encode("${MINIFLUX_ASSISTANT_SEED:-}:miniflux:" + jwt.sub)'""" in gateway
# meme sujet des deux cotes : sans cela jwt.sub ne designe pas le compte Miniflux
for path, client in (("apps-miniflux.yaml", "miniflux"), ("apps-mcp-gateway.yaml", "mcp-famille-demandes")):
    text = open("k8s/infrastructure/auth/authentik/extra/blueprints/" + path).read()
    block = text.split(f"client_id: {client}\n", 1)[1].split("\n  - ", 1)[0]
    assert "sub_mode: hashed_user_id" in block, f"{client}: sub_mode different"

found = sorted(glob.glob("/usr/lib/postgresql/*/bin/initdb")) or [p for p in [shutil.which("initdb")] if p]
if not found:
    print("MINIFLUX_ASSISTANT=PASS DATABASE=NOT_TESTED (initdb absent)")
    raise SystemExit(0)
pgbin = os.path.dirname(found[-1])
work = tempfile.mkdtemp()
data = os.path.join(work, "data")
drop = []
if os.getuid() == 0:  # PostgreSQL refuse root
    os.chown(work, pwd.getpwnam("nobody").pw_uid, -1)
    drop = ["runuser", "-u", "nobody", "--"]


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


port = free_port()
base = {**os.environ, "PGHOST": "127.0.0.1", "PGPORT": str(port), "PGDATABASE": "miniflux", "PGSSLMODE": "disable"}
for name in ("PGPASSWORD", "ASSISTANT_KEY_SEED", "DATABASE_URL"):
    base.pop(name, None)


def run(args, **kw):
    return subprocess.run(args, capture_output=True, text=True, **kw)


def sql(query, user="miniflux", ok=True, database="miniflux"):
    done = run([f"{pgbin}/psql", "-X", "-q", "-tA", "-v", "ON_ERROR_STOP=1", "-U", user, "-d", database, "-f", "-"],
               env=base, input=query)
    assert (done.returncode == 0) == ok, (query[:80], done.stderr)
    return done.stdout.strip()


def provision(seed, ok=True):
    env = {**base, "PGUSER": "miniflux_assistant", "PATH": pgbin + os.pathsep + base["PATH"]}
    if seed is not None:
        env["ASSISTANT_KEY_SEED"] = seed
    path = os.path.join(work, "provision.sql")
    with open(path, "w") as f:
        f.write(script["provision.sql"])
    os.chmod(path, 0o644)
    done = run(["sh", "-c", script["provision.sh"].replace("/script/provision.sql", path)], env=env)
    assert (done.returncode == 0) == ok, done.stderr
    if seed:
        assert seed not in done.stdout + done.stderr, "graine au journal de la tache"
    return done.stdout + done.stderr


seed, other = "GRAINEFACTICE0123456789abcdefghijklmnopqrstuv01", "r" * 32
subs = {name: hashlib.sha256(name.encode()).hexdigest() for name in ("alice", "bob", "admin")}


def token(value, sub):
    return hashlib.sha256(f"{value}:miniflux:{sub}".encode()).hexdigest()


def stored(value, sub):
    return hashlib.sha256(token(value, sub).encode()).hexdigest()


def keys():
    rows = sql("SELECT u.username, k.description, encode(k.token_hash, 'hex') FROM api_keys k JOIN users u ON u.id = k.user_id ORDER BY 1, 2")
    return [tuple(r.split("|")) for r in rows.splitlines()]


log = os.path.join(work, "pg.log")
started, server = False, None
try:
    subprocess.run([*drop, f"{pgbin}/initdb", "-D", data, "-U", "postgres", "--auth=trust"], check=True, capture_output=True)
    subprocess.run([*drop, f"{pgbin}/pg_ctl", "-D", data, "-l", log, "-w", "-o",
                    f"-p {port} -c listen_addresses=127.0.0.1 -k {work} -c log_statement=none", "start"],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    started = True
    sql("CREATE ROLE miniflux LOGIN; CREATE ROLE miniflux_assistant LOGIN", "postgres", database="postgres")
    sql("CREATE DATABASE miniflux OWNER miniflux", "postgres", database="postgres")
    sql("REVOKE CONNECT ON DATABASE miniflux FROM PUBLIC")
    binary = os.environ.get("MINIFLUX_BIN")
    url = f"postgres://miniflux@127.0.0.1:{port}/miniflux?sslmode=disable"
    if binary:
        done = run([binary, "-migrate"], env={**os.environ, "DATABASE_URL": url})
        assert done.returncode == 0, done.stderr
    else:  # les seules colonnes utiles, telles que les migrations 2.3.6 les font
        sql("""CREATE TABLE users (id SERIAL PRIMARY KEY, username text NOT NULL UNIQUE, password text, is_admin bool DEFAULT 'f',
                 openid_connect_id text NOT NULL DEFAULT '');
               CREATE UNIQUE INDEX users_openid_connect_id_idx ON users(openid_connect_id) WHERE openid_connect_id <> '';
               CREATE TABLE api_keys (id SERIAL PRIMARY KEY, user_id int NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                 description text NOT NULL, last_used_at timestamptz, created_at timestamptz DEFAULT now(),
                 token_hash bytea NOT NULL, UNIQUE (user_id, description));
               CREATE UNIQUE INDEX api_keys_token_hash_idx ON api_keys (token_hash);""")
    sql(grants)
    sql(f"""INSERT INTO users (username, is_admin, openid_connect_id) VALUES ('alice', false, '{subs["alice"]}'),
            ('bob', false, '{subs["bob"]}'), ('admin', true, '{subs["admin"]}'), ('local', false, ''), ('autre', false, 'x@exemple.test')""")

    for absent in (None, "", "x" * 31):
        provision(absent, ok=False)
        assert keys() == [], "cle creee sans graine"

    provision(seed)
    mine = "Assistant (Mes applications)"
    assert keys() == [("alice", mine, stored(seed, subs["alice"])), ("bob", mine, stored(seed, subs["bob"]))], keys()
    first = sql("SELECT id FROM api_keys ORDER BY id")
    provision(seed)
    assert sql("SELECT id FROM api_keys ORDER BY id") == first, "cle recreee sans raison"

    # cle de la personne : autre nom, puis le notre (sa date n'est pas la marque) ; jamais touchee
    sql("INSERT INTO api_keys (user_id, token_hash, description) SELECT id, '\\x01', 'mon lecteur' FROM users WHERE username = 'alice'")
    sql(f"DELETE FROM api_keys WHERE description = '{mine}' AND user_id = (SELECT id FROM users WHERE username = 'bob')")
    sql(f"INSERT INTO api_keys (user_id, token_hash, description) SELECT id, '\\x02', '{mine}' FROM users WHERE username = 'bob'")
    provision(other)  # rotation
    assert keys() == [("alice", mine, stored(other, subs["alice"])), ("alice", "mon lecteur", "01"), ("bob", mine, "02")], keys()

    sql("UPDATE users SET is_admin = true WHERE username = 'alice'")
    provision(other)
    assert keys() == [("alice", "mon lecteur", "01"), ("bob", mine, "02")], "cle d'un administrateur gardee"
    sql("UPDATE users SET is_admin = false WHERE username = 'alice'")
    provision(other)
    sql("UPDATE users SET openid_connect_id = '' WHERE username = 'alice'")
    provision(other)
    assert keys() == [("alice", "mon lecteur", "01"), ("bob", mine, "02")], "cle d'un compte delie gardee"

    # le lien passe a un autre compte : l'ancienne cle part avant que la nouvelle soit creee ; un compte en echec
    # n'arrete pas les autres
    sql(f"UPDATE users SET openid_connect_id = '{subs['alice']}' WHERE username = 'alice'")
    provision(other)
    sql("UPDATE users SET openid_connect_id = '' WHERE username = 'alice'")
    sql(f"UPDATE users SET openid_connect_id = '{subs['alice']}' WHERE username = 'local'")
    sql("""CREATE FUNCTION refuse() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
             IF NEW.user_id = (SELECT id FROM public.users WHERE openid_connect_id = '""" + subs["bob"] + """') THEN RAISE 'refus'; END IF;
             RETURN NEW; END $$""")
    sql(f"DELETE FROM api_keys WHERE description = '{mine}' AND user_id = (SELECT id FROM users WHERE username = 'bob')")
    sql("CREATE TRIGGER refuse BEFORE INSERT ON api_keys FOR EACH ROW EXECUTE FUNCTION refuse()")
    assert "en échec" in provision(other, ok=False)
    assert keys() == [("alice", "mon lecteur", "01"), ("local", mine, stored(other, subs["alice"]))], keys()
    sql("DROP TRIGGER refuse ON api_keys")
    sql(f"INSERT INTO api_keys (user_id, token_hash, description) SELECT id, '\\x02', '{mine}' FROM users WHERE username = 'bob'")
    sql("UPDATE users SET openid_connect_id = '' WHERE username = 'local'")
    provision(other)
    assert keys() == [("alice", "mon lecteur", "01"), ("bob", mine, "02")], keys()

    # la portee Authentik : l'expression executee, et la revendication que la passerelle exige
    class Loader(yaml.SafeLoader):
        pass

    Loader.add_multi_constructor("!", lambda loader, suffix, node: suffix)
    blueprint = yaml.load(open("k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml"), Loader)
    mapping = next(e["attrs"] for e in blueprint["entries"] if e.get("id") == "mcp_actualites_scope")
    assert mapping["scope_name"] == "actualites" and "fournisseur de son modèle" in mapping["description"]
    body = "def run(user, request):\n" + "".join(f"    {line}\n" for line in mapping["expression"].splitlines())
    scope = {}
    exec(body, scope)
    claims = scope["run"](None, None)
    assert claims == {"actualites": "lecture"} and f'jwt.actualites == "{claims["actualites"]}"' in gateway, claims

    # role borne
    for denied in ("SELECT password FROM users", "SELECT username FROM users", "UPDATE users SET is_admin = true",
                   "UPDATE api_keys SET created_at = now()", "DELETE FROM users", "CREATE TABLE t (x int)"):
        sql(denied, "miniflux_assistant", ok=False)
    if binary:
        for denied in ("SELECT * FROM entries", "SELECT * FROM feeds", "SELECT * FROM integrations", "SELECT * FROM web_sessions"):
            sql(denied, "miniflux_assistant", ok=False)

        sql(f"UPDATE users SET openid_connect_id = '{subs['alice']}' WHERE username = 'alice'")
        provision(seed)
        sql("DELETE FROM api_keys WHERE description <> 'Assistant (Mes applications)'; UPDATE api_keys SET created_at = '2000-01-01 00:00:00+00'")
        provision(seed)
        listen = f"127.0.0.1:{free_port()}"
        server = subprocess.Popen([binary], env={**os.environ, "DATABASE_URL": url, "LISTEN_ADDR": listen, "DISABLE_SCHEDULER_SERVICE": "1"},
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

        def get(path, key):
            try:
                with urllib.request.urlopen(urllib.request.Request(f"http://{listen}{path}", headers={"X-Auth-Token": key}), timeout=5) as r:
                    return r.status, json.load(r)
            except urllib.error.HTTPError as error:
                return error.code, None

        for _ in range(50):
            try:
                urllib.request.urlopen(f"http://{listen}/healthz", timeout=1)
                break
            except OSError:
                time.sleep(0.2)
        for name in ("alice", "bob"):
            status, me = get("/v1/me", token(seed, subs[name]))
            assert (status, me["username"]) == (200, name), (name, status)
        assert get("/v1/me", token(other, subs["alice"]))[0] == 401
        assert get("/v1/entries?limit=1", token(seed, subs["admin"]))[0] == 401

    # schema inattendu : echec clair, rien d'ecrit
    before = keys()
    sql("ALTER TABLE users RENAME COLUMN openid_connect_id TO oidc; ")
    assert "schema Miniflux inattendu" in provision(seed, ok=False)
    sql("ALTER TABLE users RENAME COLUMN oidc TO openid_connect_id")
    assert keys() == before

    with open(log, errors="replace") as f:
        journal = f.read()
    assert seed not in journal and other not in journal, "graine au journal de PostgreSQL"
    print(f"MINIFLUX_ASSISTANT=PASS DATABASE=PASS MINIFLUX={'PASS' if binary else 'NOT_TESTED'}")
finally:
    if server:
        server.terminate()
        server.wait(timeout=20)
    if started:
        subprocess.run([*drop, f"{pgbin}/pg_ctl", "-D", data, "-m", "immediate", "stop"], stdout=subprocess.DEVNULL)
    shutil.rmtree(work, ignore_errors=True)
PY
