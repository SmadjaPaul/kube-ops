#!/usr/bin/env bash
# Cle de l'agent personnel dans Grist (docs/operations/assistants-enrolement.md, route « tableaux ») : le vrai script
# cle-assistant.py sur une base SQLite temporaire, avec les colonnes de users relevees dans Grist 1.7.23. Aucun reseau.
#
#   bash tests/harness/grist-assistant-cle-test.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

python3 -I - <<'PY'
import hashlib, json, re, sqlite3, tempfile

app = "k8s/applications/catalog/grist"
script = f"{app}/cle-assistant.py"
ns = {"__name__": "cle_assistant"}
with open(script, encoding="utf-8") as f:
    exec(compile(f.read(), script, "exec"), ns)
errors = []


def check(ok, message):
    if not ok:
        errors.append(message)


image = re.search(r"gristlabs/grist:([0-9.]+)@sha256", open(f"{app}/app.yaml").read())
check(image and image[1] == ns["VERSION_RELUE"], "version de Grist differente de la version relue : relire le schema")
manifest = open(f"{app}/app.yaml").read()
check("GRIST_IDP_EXTRA_PROPS" in manifest and "value: sub}" in manifest, "Grist ne garde pas le sujet Authentik")

kust = open(f"{app}/kustomization.yaml").read()
check("name: grist-cle-assistant\n    namespace: grist" in kust, "generateur grist-cle-assistant sans namespace : la reference du volume n'est pas renommee et le pod ne demarre pas")

SCHEMA = "create table users(id integer primary key, name text, api_key text, options text, type text, first_login_at text)"
sa, sb = "a" * 64, "b" * 64
graine = "g" * 48
tmp = tempfile.mkdtemp()
chemin, etat = f"{tmp}/home.sqlite3", f"{tmp}/etat.json"
base = sqlite3.connect(chemin, isolation_level=None)
base.execute(SCHEMA)
sso = lambda sub: json.dumps({"ssoExtraInfo": {"sub": sub}})
base.executemany("insert into users(id, name, api_key, options, type) values (?,?,?,?,?)", [
    (1, "A", None, sso(sa), "login"), (2, "B", "", sso(sb), "login"), (3, "C", None, None, "login"),
    (4, "D", None, sso("x"), "login"), (5, "Service", None, sso("c" * 64), "service")])


def cles():
    return {i: k for i, k in base.execute("select id, api_key from users where api_key is not null and api_key != ''")}


def attendue(sujet):
    return hashlib.sha256(f"{graine}:grist:{sujet}".encode()).hexdigest()


# 1. La cle que la passerelle calcule (sha256 hexadecimal) est celle inscrite, pour les seuls comptes avec un sujet valide.
ns["passage"](chemin, graine, etat)
check(cles() == {1: attendue(sa), 2: attendue(sb)}, "cles inscrites differentes des cles calculees")
check(json.load(open(etat)).get("1") == hashlib.sha256(attendue(sa).encode()).hexdigest() and attendue(sa) not in open(etat).read(),
      "l'etat doit garder une empreinte, jamais la cle")
# 2. Un deuxieme passage n'ecrit rien.
base.execute("update users set first_login_at = 'x' where id = 1")
avant = base.execute("select * from users").fetchall()
ns["passage"](chemin, graine, etat)
check(base.execute("select * from users").fetchall() == avant, "un passage repete a ecrit")
# 3. Une cle propre a la personne n'est jamais remplacee.
base.execute("update users set api_key = 'cle-de-la-personne' where id = 2")
ns["passage"](chemin, graine, etat)
check(cles()[2] == "cle-de-la-personne", "une cle de la personne a ete remplacee")
# 4. Une cle supprimee par la personne le reste ; --rouvrir la rend.
base.execute("update users set api_key = null where id = 1")
ns["passage"](chemin, graine, etat)
check(1 not in cles(), "une cle supprimee par la personne a ete recreee")
ns["rouvrir"](etat)
base.execute("update users set api_key = null where id = 2")
ns["passage"](chemin, graine, etat)
check(cles() == {1: attendue(sa), 2: attendue(sb)}, "la reouverture ne recree pas les cles")
# 5. Une graine changee remplace la cle de la tache, pas une cle de la personne.
ancienne = attendue(sa)
graine = "h" * 48
ns["passage"](chemin, graine, etat)
check(cles()[1] == attendue(sa) != ancienne, "graine changee : cle de la tache non remplacee")
# 6. Un compte qui perd son sujet perd la cle de la tache.
base.execute("update users set options = null where id = 2")
ns["passage"](chemin, graine, etat)
check(2 not in cles(), "un compte sans sujet garde la cle de la tache")
# 7. Une graine absente retire les cles de la tache et rien d'autre.
base.execute("insert into users(id, name, api_key, options, type) values (9, 'P', 'cle-propre', null, 'login')")
try:
    ns["passage"](chemin, "", etat)
    check(False, "graine absente acceptee")
except ns["Refus"]:
    pass
check(cles() == {9: "cle-propre"}, "graine absente : cles de la tache restantes ou cle de la personne touchee")
# 8. Schema inattendu : rien n'est ecrit.
base.execute("alter table users rename column api_key to cle")
try:
    ns["passage"](chemin, graine, etat)
    check(False, "schema inattendu accepte")
except ns["Refus"]:
    pass
if errors:
    print("GRIST_ASSISTANT_CLE=FAIL"); print("\n".join(errors)); raise SystemExit(1)
print("GRIST_ASSISTANT_CLE=PASS")
PY
