#!/usr/bin/env bash
# Foyers communs aux applications (docs/operations/foyers.md) : composition hors du dépôt public, aucun droit
# attaché à un foyer, équipes Vikunja limitées aux foyers de la personne.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

python3 - <<'PY'
import glob, re, types, yaml

class Loader(yaml.SafeLoader):
    pass

def tag(loader, suffix, node):
    if isinstance(node, yaml.SequenceNode):
        return ["!" + suffix, loader.construct_sequence(node, deep=True)]
    return ["!" + suffix, loader.construct_scalar(node)]

Loader.add_multi_constructor("!", tag)
load = lambda p: yaml.load(open(p, encoding="utf-8"), Loader=Loader)
auth = "k8s/infrastructure/auth/authentik"

# 1. La composition vient de Doppler ; le modèle impose le préfixe.
es = load(f"{auth}/extra/foyers-externalsecret.yaml")
assert [d["remoteRef"]["key"] for d in es["spec"]["data"]] == ["APP_AUTHENTIK_FOYERS"]
modele = es["spec"]["target"]["template"]["data"]["foyers.yaml"]
assert 'name: {{ printf "foyer-%s" .id | toJson }}' in modele and "is_superuser: false" in modele
# ESO 2.14.0 embarque un sprig réduit, sans `fail` : le modèle entier ne se charge plus (panne du 02/01/2027).
assert not re.search(r"\bfail\b", modele), "fonction `fail` absente d'ESO"

# 2. Seul le worker lit ce blueprint, et son absence ne bloque pas le démarrage.
values = load(f"{auth}/values.yaml")
volume = next(v for v in values["worker"]["volumes"] if v["name"] == "foyers")
assert volume["secret"] == {"secretName": es["spec"]["target"]["name"], "optional": True}
mount = next(m for m in values["worker"]["volumeMounts"] if m["name"] == "foyers")
assert mount["mountPath"].startswith("/blueprints/mounted/") and mount["readOnly"] is True

# 3. Aucun blueprint public ne déclare un foyer ni ne lui donne un accès.
def groupes_foyer(noeud):
    if isinstance(noeud, dict):
        noeud = list(noeud.values())
    if isinstance(noeud, list):
        return any(groupes_foyer(n) for n in noeud)
    return isinstance(noeud, str) and noeud.startswith("foyer-")

for chemin in glob.glob(f"{auth}/extra/blueprints/*.yaml"):
    assert not groupes_foyer(load(chemin)), f"{chemin} : foyer nommé dans le dépôt public"

# 4. La claim ne contient que les foyers, et Vikunja demande ce scope.
entrees = load(f"{auth}/extra/blueprints/apps-vikunja.yaml")["entries"]
portee = next(e for e in entrees if e.get("id") == "vikunja_foyers")
provider = next(e for e in entrees if e.get("id") == "vikunja_provider")
assert ["!KeyOf", "vikunja_foyers"] in provider["attrs"]["property_mappings"]
code = "def claim(request):\n" + "".join("  " + l + "\n" for l in portee["attrs"]["expression"].splitlines())
exec(code)
G = lambda name, **attributes: types.SimpleNamespace(name=name, attributes=attributes)
def groupes(*gs):
    return claim(types.SimpleNamespace(user=types.SimpleNamespace(all_groups=lambda: gs)))["vikunja_groups"]
assert groupes(G("family"), G("authentik-admins"), G("foyer-x")) == []
assert groupes(G("family"), G("foyer-a", foyer={"nom": "A"}), G("foyer-b", foyer={"nom": "B"})) == [
    {"name": "A", "oidcID": "foyer-a"}, {"name": "B", "oidcID": "foyer-b"}]

pods = [d for d in yaml.safe_load_all(open("k8s/applications/catalog/vikunja/deployment.yaml")) if d and d["kind"] == "Deployment"]
env = {e["name"]: e.get("value") for d in pods for c in d["spec"]["template"]["spec"]["containers"] for e in c.get("env", [])}
assert env["VIKUNJA_AUTH_OPENID_PROVIDERS_AUTHENTIK_SCOPE"].split() == [
    "openid", "profile", "email", portee["attrs"]["scope_name"]]
PY
echo "AUTHENTIK_FOYERS=PASS"
