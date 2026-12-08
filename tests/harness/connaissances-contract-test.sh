#!/usr/bin/env bash
# PLT-813 : contrat statique des connaissances (modèle, flux de référence, règles).
# Le lot 1 fige le modèle sur données fictives : trois intentions, cinq états, des flux
# de référence (OPML + listes) et des règles de capture idempotentes. Le contrat refuse un
# modèle hors de ce cadre, une règle qui marque lu / supprime un ajout humain / importe
# en masse / n'est pas idempotente / écrit ailleurs que dans Karakeep, une catégorie hors
# de l'intention, une liste étrangère ou partagée par deux états, une clé d'identité hors
# de son service, un egress "applique" dont le manifeste ne refuse pas les plages annoncées,
# une URL privée ou porteuse d'un secret, un flux sans règle de capture, et une fixture
# qui ne couvre pas chaque plage ni chaque hôte refusés.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
config_dir="$repo_root/config/connaissances"
fixtures_dir="$repo_root/tests/fixtures/connaissances"
doc="$repo_root/docs/contracts/connaissances-v1.md"

for path in "$config_dir/modele.yaml" "$config_dir/flux-lists.yaml" \
  "$config_dir/flux-reference.opml" "$doc"; do
  [[ -f "$path" ]] || { echo "CONNAISSANCES_CONTRACT=FAIL reason=fichier_absent path=$path" >&2; exit 1; }
done

python3 -I - "$repo_root" "$config_dir" "$fixtures_dir" "$doc" <<'PY'
import copy
import ipaddress
import os
import re
import sys
import urllib.parse
import xml.etree.ElementTree as ET
import yaml

repo_root, config_dir, fixtures_dir, doc_path = sys.argv[1:5]
errors = []
INTENTIONS = ["regarder", "apprendre", "extraire"]
ETATS = ["inbox", "a_lire", "a_assimiler", "assimile", "references"]
TYPES = ["rss", "youtube", "github"]
# Une intention est une catégorie, un état est sa propre liste, les axes sont indépendants.
SERVICE_CIBLE = "karakeep"
SERVICES_EGRESS = ["karakeep", "miniflux"]
# Plages refusées par l'egress des deux services (le manifeste les porte en `except`).
PLAGES = {"10.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/4"}
# Le refus de capture refuse en plus la boucle locale.
PLAGES_REFUS = PLAGES | {"127.0.0.0/8"}
# Une clé par service : le nom de la clé est celui du service.
CLES = {"hermes": "APP_HERMES_API_TOKEN", "karakeep": "APP_KARAKEEP_API_TOKEN", "miniflux": "APP_MINIFLUX_API_TOKEN"}
# Invariants de toute règle : rejeu sans effet, jamais de marquage lu ni d'import massif, jamais de suppression.
INVARIANTS = {"idempotency_key": "url+intention", "on_replay": "noop", "scope": "signets_crees_par_la_regle",
              "mark_read": False, "mass_import": False, "deletes_human_additions": False}
ACTIONS_OK = {"creer_signet_si_absent", "ajouter_a_la_liste"}
load = lambda path: yaml.safe_load(open(path, encoding="utf-8"))
# Paramètres de refus lus du modèle, partagés par le contrôle des URL et celui des fixtures.
REFUS = {}


# --- modèle : intentions, états, catégories, règles, identités, egress.
def problemes_regle(regle, referentiel):
    out = []
    rid = regle.get("id", "<sans-id>")
    for champ, valeur in INVARIANTS.items():
        if regle.get(champ) != valeur:
            out.append(f"{champ} regle={rid}")
    actions = regle.get("actions") or []
    if set(actions) != ACTIONS_OK:
        out.append(f"actions_incompletes regle={rid}")
    for action in actions:
        if action not in ACTIONS_OK:
            out.append(f"action_interdite regle={rid} action={action}")
    for bloc, champ, attendus in referentiel:
        if (regle.get(bloc) or {}).get(champ) not in attendus:
            out.append(f"{champ}_inconnu regle={rid}")
    if (regle.get("destination") or {}).get("service") != SERVICE_CIBLE:
        out.append(f"destination_inconnue regle={rid}")
    if (regle.get("destination") or {}).get("category") != (regle.get("source") or {}).get("intention"):
        out.append(f"categorie_hors_intention regle={rid}")
    if not set((regle.get("source") or {}).get("types") or []) <= set(TYPES):
        out.append(f"type_de_collecte_inconnu regle={rid}")
    return out


def plages_refusees(chemin):
    """Plages qu'un manifeste refuse : les `except` d'un toCIDRSet couvrant tout l'espace."""
    refus = set()
    for regle in ((load(chemin).get("spec") or {}).get("egress") or []):
        for bloc in regle.get("toCIDRSet") or []:
            if bloc.get("cidr") == "0.0.0.0/0":
                refus.update(str(c) for c in bloc.get("except") or [])
    return refus


def problemes_egress(entree):
    out = []
    service, refuse = entree.get("service"), set(entree.get("refuse_cidr") or [])
    if not PLAGES <= refuse:
        out.append(f"reason=egress_incomplet service={service}")
    chemin = os.path.join(repo_root, str(entree.get("policy")))
    if not os.path.isfile(chemin):
        out.append(f"reason=politique_absente service={service}")
        return out
    if entree.get("state") == "applique":
        refuses = plages_refusees(chemin)
        out.extend(f"reason=plage_non_refusee service={service} cidr={c}"
                   for c in sorted(refuse) if c not in refuses)
    elif not entree.get("reason"):
        out.append(f"reason=egress_a_aligner_sans_motif service={service}")
    return out


def problemes_refus(refus):
    """Politique de refus de capture : schéma, identifiants, paramètres, plages et hôtes."""
    out = []
    schemas = set(refus.get("schemes_allowed") or [])
    plages = [str(c) for c in refus.get("cidr_refused") or []]
    hotes = {h.lower() for h in refus.get("hosts_refused") or []}
    params = {p.lower() for p in refus.get("params_refused") or []}
    if schemas != {"https"}:
        out.append(f"reason=schemas_non_autorises obtenu={sorted(schemas)}")
    if not (schemas and plages and params):
        out.append("reason=politique_de_refus_incomplete")
    if not refus.get("userinfo_refused"):
        out.append("reason=identifiants_non_refuses")
    if not hotes:
        out.append("reason=aucun_hote_refuse")
    if not PLAGES_REFUS <= set(plages):
        out.append(f"reason=plages_refusees_incompletes obtenu={sorted(plages)}")
    return out


def problemes_modele(modele):
    out = []
    intentions = modele.get("intentions") or []
    if [i.get("id") for i in intentions] != INTENTIONS:
        out.append(f"reason=intentions obtenu={[i.get('id') for i in intentions]}")
    etats = modele.get("states") or []
    if [e.get("id") for e in etats] != ETATS:
        out.append(f"reason=etats obtenu={[e.get('id') for e in etats]}")
    if [e.get("rank") for e in etats] != list(range(len(ETATS))):
        out.append(f"reason=rangs obtenu={[e.get('rank') for e in etats]}")
    listes = {e.get("id"): e.get("list") for e in etats}
    if sorted(listes) != sorted(ETATS):
        out.append(f"reason=listes obtenu={sorted(listes)}")
    if len(set(listes.values())) != len(ETATS):
        out.append("reason=liste_partagee_entre_etats")
    for etat in etats:
        if etat.get("list") != etat.get("id"):
            out.append(f"reason=liste_etrangere etat={etat.get('id')} list={etat.get('list')}")
    categories = {c.get("name"): c.get("intention") for c in (modele.get("categories") or [])}
    if sorted(categories) != sorted(INTENTIONS):
        out.append(f"reason=categories obtenu={sorted(categories)}")
    for nom, intention in sorted(categories.items()):
        if intention != nom:
            out.append(f"reason=categorie_hors_intention categorie={nom} intention={intention}")
    regles = modele.get("rules") or []
    if [r.get("id") for r in regles] != ["capture-regarder", "capture-apprendre", "capture-extraire"]:
        out.append(f"reason=regles obtenu={[r.get('id') for r in regles]}")
    referentiel = [("source", "intention", INTENTIONS), ("destination", "category", sorted(categories)),
                   ("destination", "list", sorted(listes))]
    for regle in regles:
        out.extend(f"regle={regle.get('id')} {p}" for p in problemes_regle(regle, referentiel))
    identites = modele.get("identities") or []
    if sorted(i.get("service") for i in identites) != sorted(CLES):
        out.append(f"reason=identites obtenu={sorted(i.get('service') for i in identites)}")
    cles = [i.get("key") for i in identites]
    if len(cles) != len(set(cles)):
        out.append("reason=cle_partagee_entre_services")
    for identite in identites:
        if identite.get("key") != CLES.get(identite.get("service")):
            out.append(f"reason=cle_hors_service service={identite.get('service')}")
        if any(champ in identite for champ in ("value", "valeur", "token", "secret")):
            out.append(f"reason=valeur_dans_le_modele service={identite.get('service')}")
    egress = modele.get("egress") or []
    if sorted(e.get("service") for e in egress) != sorted(SERVICES_EGRESS):
        out.append(f"reason=egress_services obtenu={sorted(e.get('service') for e in egress)}")
    for entree in egress:
        out.extend(problemes_egress(entree))
    out.extend(problemes_refus(modele.get("capture_refusal") or {}))
    return out


# --- flux de référence : filtres déterministes, un flux couvert par une règle, un refus qui mord.
def problemes_flux(flux, modele):
    out = []
    regles = modele.get("rules") or []
    sources = flux.get("sources") or []
    if sorted({s.get("type") for s in sources}) != sorted(TYPES):
        out.append(f"reason=types_incomplets obtenu={sorted({s.get('type') for s in sources})}")
    for source in sources:
        intention, type_ = source.get("intention"), source.get("type")
        if intention not in INTENTIONS:
            out.append(f"reason=intention_inconnue intention={intention}")
        elif not any((r.get("source") or {}).get("intention") == intention and
                     type_ in ((r.get("source") or {}).get("types") or []) for r in regles):
            out.append(f"reason=flux_sans_regle intention={intention} type={type_}")
        for entree in source.get("feeds") or []:
            filtre = entree.get("filter") or {}
            if filtre.get("field") != "url":
                out.append(f"reason=champ_de_filtre_inconnu id={entree.get('id')} field={filtre.get('field')}")
            try:
                if not re.search(str(filtre.get("pattern")), str(entree.get("url"))):
                    out.append(f"reason=filtre_ne_selectionne_pas_son_flux url={entree.get('url')}")
            except re.error:
                out.append(f"reason=motif_de_filtre_invalide id={entree.get('id')}")
            if motif_refus(entree.get("url")):
                out.append(f"reason=url_refusee url={entree.get('url')}")
    return out


def motif_refus(url):
    """Motif du refus d'une URL de capture, ou None si l'URL est capturable."""
    parts = urllib.parse.urlsplit(str(url))
    if parts.scheme not in REFUS["schemas"]:
        return "schema_non_autorise"
    if REFUS["userinfo"] and (parts.username or parts.password):
        return "identifiants_dans_url"
    host = (parts.hostname or "").lower()
    if host in REFUS["hotes"]:
        return "hote_refuse"
    if any(cle.lower() in REFUS["params"] for cle, _ in urllib.parse.parse_qsl(parts.query, keep_blank_values=True)):
        return "parametre_secret"
    try:
        adresse = ipaddress.ip_address(host)
        return "adresse_refusee" if any(adresse in r for r in REFUS["plages"]) else None
    except ValueError:
        return None


def cas_attendus():
    """Cas de refus que la fixture doit couvrir : schéma, identifiants, paramètre, chaque plage, chaque hôte."""
    cas = {"schema_non_autorise", "identifiants_dans_url", "parametre_secret"}
    for cidr in REFUS["plages_refusees"]:
        cas.add(f"plage:{cidr}")
    for hote in REFUS["hotes"]:
        cas.add(f"hote:{hote}")
    return cas


def cas_couverts(urls):
    """Cas de refus effectivement couverts par la fixture."""
    couverts = set()
    for url in urls:
        motif = motif_refus(url)
        if motif is None:
            continue
        if motif in ("schema_non_autorise", "identifiants_dans_url", "parametre_secret"):
            couverts.add(motif)
        elif motif == "hote_refuse":
            couverts.add(f"hote:{(urllib.parse.urlsplit(url).hostname or '').lower()}")
        elif motif == "adresse_refusee":
            adresse = ipaddress.ip_address(urllib.parse.urlsplit(url).hostname)
            for cidr in REFUS["plages_refusees"]:
                if adresse in ipaddress.ip_network(cidr):
                    couverts.add(f"plage:{cidr}")
    return couverts


modele = load(os.path.join(config_dir, "modele.yaml"))
flux = load(os.path.join(config_dir, "flux-lists.yaml"))

# --- refus de capture : URL privées ou porteuses d'un secret.
refus = modele.get("capture_refusal") or {}
REFUS["schemas"] = set(refus.get("schemes_allowed") or [])
REFUS["plages"] = [ipaddress.ip_network(c) for c in refus.get("cidr_refused") or []]
REFUS["plages_refusees"] = [str(c) for c in refus.get("cidr_refused") or []]
REFUS["hotes"] = {h.lower() for h in refus.get("hosts_refused") or []}
REFUS["params"] = {p.lower() for p in refus.get("params_refused") or []}
REFUS["userinfo"] = bool(refus.get("userinfo_refused"))

errors.extend(problemes_modele(modele))
errors.extend(problemes_flux(flux, modele))

# --- l'OPML et les listes décrivent les mêmes flux.
opml = ET.parse(os.path.join(config_dir, "flux-reference.opml")).getroot().find("body")
groupes = opml.findall("outline") if opml is not None else []
opml_urls = [(n.get("xmlUrl"), g.get("text")) for g in groupes for n in g.findall("outline")]
urls_listes = [(e.get("url"), s.get("intention")) for s in flux.get("sources") or [] for e in s.get("feeds") or []]
for url, intention in opml_urls + urls_listes:
    if motif_refus(url):
        errors.append(f"reason=url_refusee url={url}")
    if intention not in INTENTIONS:
        errors.append(f"reason=intention_inconnue intention={intention} url={url}")
if sorted(opml_urls) != sorted(urls_listes):
    errors.append("reason=opml_et_listes_desaccord")
if sorted({i for _, i in opml_urls + urls_listes}) != sorted(INTENTIONS):
    errors.append("reason=intentions_sans_flux")

# --- fixtures négatives : le refus doit mordre, sur chaque plage et chaque hôte refusés.
fixture_urls = [n.get("xmlUrl") for n in
                ET.parse(os.path.join(fixtures_dir, "flux-interdits.opml")).getroot().iter("outline")
                if n.get("xmlUrl")]
for url in fixture_urls:
    if not motif_refus(url):
        errors.append(f"reason=fixture_url_non_refusee url={url}")
for cas in sorted(cas_attendus() - cas_couverts(fixture_urls)):
    errors.append(f"reason=fixture_sans_cas cas={cas}")

# --- mutations : chaque règle du contrat doit mordre sur une copie mutée.
def mutation(nom, zone, appliquer):
    copie = copy.deepcopy({"modele": modele, "flux": flux}[zone])
    appliquer(copie)
    trouves = problemes_modele(copie) if zone == "modele" else problemes_flux(copie, modele)
    if not trouves:
        errors.append(f"reason=mutation_non_refusee mutation={nom}")


regles = modele.get("rules") or []
categories = {c.get("name"): c.get("intention") for c in (modele.get("categories") or [])}
listes = {e.get("id"): e.get("list") for e in (modele.get("states") or [])}
referentiel = [("source", "intention", INTENTIONS), ("destination", "category", sorted(categories)),
               ("destination", "list", sorted(listes))]
if regles:
    for mutation_regle in ({"mark_read": True}, {"deletes_human_additions": True},
                           {"actions": ["creer_signet_si_absent", "supprimer_signet"]},
                           {"destination": {"service": "karakeep", "category": "apprendre", "list": "inbox"}}):
        copie = dict(regles[0])
        copie.update(mutation_regle)
        if not problemes_regle(copie, referentiel):
            errors.append(f"reason=mutation_non_refusee mutation={mutation_regle}")

mutation("categorie_hors_intention", "modele", lambda m: m["categories"][0].__setitem__("intention", "apprendre"))
mutation("liste_etrangere", "modele", lambda m: m["states"][1].__setitem__("list", "inbox"))
mutation("destination_hors_karakeep", "modele", lambda m: m["rules"][0]["destination"].__setitem__("service", "hermes"))
mutation("actions_incompletes", "modele", lambda m: m["rules"][0].__setitem__("actions", ["creer_signet_si_absent"]))
mutation("cle_hors_service", "modele", lambda m: m["identities"][0].__setitem__("key", "APP_KARAKEEP_API_TOKEN"))
mutation("egress_service_manquant", "modele", lambda m: m["egress"].pop(1))
mutation("egress_plage_manquante", "modele", lambda m: m["egress"][0]["refuse_cidr"].remove("169.254.0.0/16"))
mutation("refus_schema_ajoute", "modele", lambda m: m["capture_refusal"]["schemes_allowed"].append("http"))
mutation("refus_plage_manquante", "modele", lambda m: m["capture_refusal"]["cidr_refused"].remove("127.0.0.0/8"))
mutation("refus_hote_vide", "modele", lambda m: m["capture_refusal"].__setitem__("hosts_refused", []))
mutation("filtre_champ_etranger", "flux", lambda f: f["sources"][0]["feeds"][0]["filter"].__setitem__("field", "title"))
mutation("filtre_motif_etranger", "flux",
         lambda f: f["sources"][0]["feeds"][0]["filter"].__setitem__("pattern", "^https://autre\\.invalid/"))
mutation("flux_type_sans_regle", "flux", lambda f: f["sources"][1].__setitem__("type", "github"))

# --- le plan de tests save API/UI est écrit, et les plages refusées y sont nommées.
doc = open(doc_path, encoding="utf-8").read()
for marqueur in ("Plan de tests save API/UI", "API save", "UI save", "NOT_TESTED", "RUNTIME", "marquage lu automatique",
                 "RFC 1918", "boucle locale", "lien local", "CGNAT", "multicast"):
    if marqueur not in doc:
        errors.append(f"reason=doc_sans_marqueur marqueur={marqueur}")

if errors:
    for erreur in errors:
        print(f"CONNAISSANCES_CONTRACT=FAIL {erreur}", file=sys.stderr)
    sys.exit(1)
PY

echo "CONNAISSANCES_CONTRACT=PASS STATIC; RUNTIME=NOT_TESTED"
