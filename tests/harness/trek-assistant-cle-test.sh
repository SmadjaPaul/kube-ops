#!/usr/bin/env bash
# Cle de l'agent personnel dans TREK (docs/operations/voyages-assistant.md) : le vrai script cle-assistant.py sur une
# base SQLite temporaire, avec les tables de TREK 5.3.0 relevees sur l'image. Aucun reseau, aucune ecriture ici.
#
#   bash tests/harness/trek-assistant-cle-test.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

python3 -I - <<'PY'
import hashlib, os, re, signal, sqlite3, subprocess, sys, tempfile, time

app = "k8s/applications/catalog/trek"
script = f"{app}/cle-assistant.py"
ns = {"__name__": "cle_assistant"}
with open(script, encoding="utf-8") as f:
    exec(compile(f.read(), script, "exec"), ns)
errors = []


def check(ok, message):
    if not ok:
        errors.append(message)


# Une montee de TREK demande de relire son schema : la version epinglee doit etre la version relue.
image = re.search(r"mauriceboe/trek:([0-9.]+)@sha256", open(f"{app}/deployment.yaml").read())
check(image and image[1] == ns["VERSION_RELUE"], "version de TREK differente de la version relue : relire le schema OAuth")
check(not {"trips:delete", "trips:share"} & set(ns["PORTEES"]), "portee de suppression ou de partage")

SCHEMA = """
create table users(id integer primary key, username text, email text, role text not null default 'user', oidc_sub text,
  oidc_issuer text, is_guest integer not null default 0);
create table oauth_clients(id text primary key, user_id integer references users(id) on delete cascade, name text not null,
  client_id text unique not null, client_secret_hash text not null, redirect_uris text not null default '[]',
  allowed_scopes text not null default '[]', created_at datetime default current_timestamp,
  is_public integer not null default 0, created_via text not null default 'settings_ui',
  allows_client_credentials integer not null default 0);
create table oauth_tokens(id integer primary key autoincrement, client_id text not null references oauth_clients(client_id)
  on delete cascade, user_id integer not null references users(id) on delete cascade, access_token_hash text unique not null,
  refresh_token_hash text unique not null, scopes text not null default '[]', access_token_expires_at datetime not null,
  refresh_token_expires_at datetime not null, revoked_at datetime, created_at datetime default current_timestamp,
  parent_token_id integer references oauth_tokens(id), audience text);
create table addons(id text primary key, name text not null, description text, type text not null default 'global',
  icon text default 'Puzzle', enabled integer default 0, config text default '{}', sort_order integer default 0);
insert into addons(id, name) values ('mcp', 'MCP'), ('autre', 'Autre');
"""
ISSUER = "https://auth.smadja.dev/application/o/trek/"
os.environ["APP_URL"] = "https://voyages.smadja.dev"
seed = "GRAINEFACTICE0123456789abcdefghijklmnopqrstuvw"
sub, other = (hashlib.sha256(p.encode()).hexdigest() for p in ("proprietaire", "autre"))
work = tempfile.mkdtemp()


def database(name, *users, schema=SCHEMA):
    path = os.path.join(work, name)
    base = sqlite3.connect(path)
    base.executescript(schema)
    for user in users:
        base.execute("insert into users(id, role, oidc_sub, oidc_issuer, is_guest) values (?, ?, ?, ?, ?)", user)
    base.commit()
    base.execute("pragma journal_mode=wal")
    return path, base


def rows(base, sql):
    return base.execute(sql).fetchall()


def run(path, value=seed):
    try:
        return ns["passage"](path, value, ISSUER)
    except ns["Refus"] as refus:
        return str(refus).split()[0]


owner = (1, "admin", sub, ISSUER, 0)
others = [(2, "user", other, ISSUER, 0), (3, "admin", None, None, 0), (4, "admin", "f" * 64, "https://ailleurs/", 0),
          (5, "admin", "court", ISSUER, 0)]
path, base = database("ok.db", owner, *others)
before = list(base.iterdump())
for short in ("", "x" * 31):
    check(run(path, short) == "GRAINE_ABSENTE" and list(base.iterdump()) == before, "graine vide ou courte : une ecriture")
check(run(path) == 2, "comptes non inscrits (administrateur et membre)")
tokens = rows(base, "select user_id, access_token_hash, audience, scopes from oauth_tokens")
expected = hashlib.sha256(("trekoa_" + hashlib.sha256(f"{seed}:trek:{sub}".encode()).hexdigest()).encode()).hexdigest()
expected2 = hashlib.sha256(("trekoa_" + hashlib.sha256(f"{seed}:trek:{other}".encode()).hexdigest()).encode()).hexdigest()
check(sorted(t[:3] for t in tokens) == [(1, expected, "https://voyages.smadja.dev/mcp"), (2, expected2, "https://voyages.smadja.dev/mcp")],
      "jeton : compte, empreinte ou audience")
check(tokens and all("trips:delete" not in t[3] and "trips:share" not in t[3] for t in tokens), "portees")
check(rows(base, "select id, enabled from addons order by id") == [("autre", 0), ("mcp", 1)], "module : autre que mcp, ou non active")
dump = "\n".join(base.iterdump())
check(seed not in dump and "trekoa_" not in dump, "graine ou jeton en clair dans la base")
check(run(path) == 2 and "\n".join(base.iterdump()) == dump, "second passage : la base change")
# Module coupe par l'administrateur, puis graine changee : le jeton est remplace, le module reste coupe.
base.execute("update addons set enabled = 0 where id = 'mcp'")
base.commit()
check(run(path, seed[::-1]) == 2, "rotation de la graine")
check(len(rows(base, "select 1 from oauth_tokens")) == 2 and expected not in [r[0] for r in rows(base, "select access_token_hash from oauth_tokens")],
      "rotation : ancien jeton garde")
check(rows(base, "select enabled from addons where id = 'mcp'") == [(0,)], "module reactive contre l'administrateur")
# Session revoquee par la personne : rien n'est recree, ni avec une autre graine, ni pour un autre sujet.
base.execute("update oauth_tokens set revoked_at = current_timestamp")
base.commit()
revoked = rows(base, "select * from oauth_tokens")
for value in (seed[::-1], seed, "n" * 48):
    check(run(path, value) == 0 and rows(base, "select * from oauth_tokens") == revoked, "session revoquee recreee")
base.execute("update users set oidc_sub = ? where id = 1", ("e" * 64,))
base.commit()
check(run(path, "n" * 48) == 0 and rows(base, "select * from oauth_tokens") == revoked, "revocation perdue avec un autre sujet")
# Reouverture : le geste exact de la doc, puis le passage suivant.
subprocess.run([sys.executable, "-I", script, "--rouvrir"], check=True, env={**os.environ, "SQLITE_BASE": path},
               capture_output=True)
check(rows(base, "select 1 from oauth_tokens") == [] and run(path) == 2, "reouverture")
check(rows(base, "select enabled from addons where id = 'mcp'") == [(0,)], "reouverture : module reactive")
# Un compte qui n'est plus relie a Authentik perd son jeton ; l'autre garde le sien.
path, base = database("parti.db", owner, *others[:1])
run(path)
base.execute("update users set oidc_sub = null where id = 1")
base.commit()
check(run(path) == 1 and [r[0] for r in rows(base, "select user_id from oauth_tokens")] == [2], "jeton d'un compte delie garde")
# Une session revoquee ne ferme que le compte concerne.
base.execute("update users set oidc_sub = ? where id = 1", (sub,))
base.commit()
run(path)
base.execute("update oauth_tokens set revoked_at = current_timestamp where user_id = 2")
base.commit()
check(run(path) == 1 and len(rows(base, "select 1 from oauth_tokens where revoked_at is null")) == 1, "revocation d'un compte : l'autre perd son jeton")
# Un invite n'est jamais ouvert, ni un compte d'un autre emetteur.
path, base = database("invite.db", (7, "user", other, ISSUER, 1), others[2])
check(run(path) == 0 and rows(base, "select 1 from oauth_tokens") == [], "invite ou autre emetteur ouvert")
# Schema inconnu : rien n'est ajoute, et le jeton deja inscrit est retire tant que ses colonnes sont lisibles.
for name, change in (("colonne.db", "alter table oauth_tokens add column device text"), ("table.db", "drop table addons"),
                     ("users.db", "alter table users drop column oidc_sub")):
    path, base = database(name, owner)
    run(path)
    base.execute(change)
    base.commit()
    check(run(path) == "SCHEMA_INATTENDU" and rows(base, "select 1 from oauth_tokens") == []
          and len(rows(base, "select 1 from oauth_clients")) == 1, f"schema inconnu : {name}")
path, base = database("illisible.db", owner, schema=SCHEMA + "alter table oauth_tokens drop column revoked_at;")
before = list(base.iterdump())
check(run(path) == "SCHEMA_INATTENDU" and list(base.iterdump()) == before, "schema illisible : une ecriture")
# Graine disparue : le jeton actif est retire.
path, base = database("graine.db", owner)
run(path)
check(run(path, "") == "GRAINE_ABSENTE" and rows(base, "select 1 from oauth_tokens") == [], "graine disparue : jeton garde")
# Base absente : jamais creee.
absent = os.path.join(work, "absente.db")
try:
    ns["passage"](absent, seed, ISSUER)
    errors.append("base absente : passage sans erreur")
except sqlite3.OperationalError:
    check(not os.path.exists(absent), "base creee par la tache")
# Le processus ne sort pas sur une erreur, n'ecrit aucune valeur et s'arrete sur SIGTERM.
graine = os.path.join(work, "graine")
with open(graine, "w") as f:
    f.write(seed)
process = subprocess.Popen([sys.executable, "-I", script], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                           env={**os.environ, "SQLITE_BASE": absent, "GRAINE_FICHIER": graine, "OIDC_ISSUER": ISSUER,
                                "INTERVALLE_S": "1", "PORT_MESURES": "0"})
time.sleep(2.5)
check(process.poll() is None, "le processus sort sur une erreur")
process.send_signal(signal.SIGTERM)
try:
    output = process.communicate(timeout=10)[0]
    check(process.returncode == 0 and seed not in output and "OperationalError" in output, f"arret : {process.returncode} {output[:300]}")
except subprocess.TimeoutExpired:
    process.kill()
    errors.append("SIGTERM ignore")

for error in errors:
    print(f"FAIL {error}", file=sys.stderr)
print(f"TREK_ASSISTANT_CLE={'FAIL' if errors else 'PASS'}")
sys.exit(1 if errors else 0)
PY
