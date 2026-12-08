#!/usr/bin/env bash
# PLT-813 : contrat statique des connaissances (modèle, flux de référence, règles).
# Le lot 1 fige le modèle sur données fictives : trois intentions, cinq états, des flux
# de référence (OPML + listes) et des règles de capture idempotentes. Le contrat refuse un
# modèle hors de ce cadre, une règle qui marque lu / supprime un ajout humain / importe
# en masse / n'est pas idempotente, une catégorie hors de l'intention, une liste partagée
# par deux états, une URL privée ou porteuse d'un secret, un flux absent de l'OPML, un
# egress "applique" dont le manifeste ne refuse pas les plages annoncées.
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
import ipaddress, os, re, sys, urllib.parse
import xml.etree.ElementTree as ET
import yaml

repo_root, config_dir, fixtures_dir, doc_path = sys.argv[1:5]
errors = []
INTENTIONS = ["regarder", "apprendre", "extraire"]
ETATS = ["inbox", "a_lire", "a_assimiler", "assimile", "references"]
TYPES = ["rss", "youtube", "github"]
PLAGES = {"10.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/4"}
# Invariants de toute règle : rejeu sans effet, jamais de marquage lu ni d'import massif, jamais de suppression.
INVARIANTS = {"idempotency_key": "url+intention", "on_replay": "noop", "scope": "signets_crees_par_la_regle",
              "mark_read": False, "mass_import": False, "deletes_human_additions": False}
ACTIONS_OK = {"creer_signet_si_absent", "ajouter_a_la_liste"}
load = lambda path: yaml.safe_load(open(path, encoding="utf-8"))

def expect(obtenu, attendu, raison):
    if obtenu != attendu:
        errors.append(f"{raison} attendu={attendu} obtenu={obtenu}")

modele = load(os.path.join(config_dir, "modele.yaml"))
flux = load(os.path.join(config_dir, "flux-lists.yaml"))
categories = {c["name"]: c["intention"] for c in modele["categories"]}
listes = {s["id"]: s["list"] for s in modele["states"]}

# --- modèle : trois intentions, cinq états, une catégorie et une liste par état.
expect([i["id"] for i in modele["intentions"]], INTENTIONS, "reason=intentions")
expect([e["id"] for e in modele["states"]], ETATS, "reason=etats")
expect([e["rank"] for e in modele["states"]], [0, 1, 2, 3, 4], "reason=rangs")
expect(sorted(categories), sorted(INTENTIONS), "reason=categories")
expect(sorted(listes), sorted(ETATS), "reason=listes")
expect(len(set(listes.values())), len(ETATS), "reason=liste_partagee_entre_etats")

# --- règles : idempotence, pas de marquage lu, pas de suppression humaine.
REFERENTIEL = [("source", "intention", INTENTIONS), ("destination", "category", list(categories)),
               ("destination", "list", list(listes))]

def rule_problemes(regle):
    out = []
    rid = regle.get("id", "<sans-id>")
    for champ, valeur in INVARIANTS.items():
        if regle.get(champ) != valeur:
            out.append(f"{champ} regle={rid}")
    for action in regle.get("actions") or []:
        if action not in ACTIONS_OK:
            out.append(f"action_interdite regle={rid} action={action}")
    for bloc, champ, attendus in REFERENTIEL:
        if (regle.get(bloc) or {}).get(champ) not in attendus:
            out.append(f"{champ}_inconnu regle={rid}")
    if (regle.get("destination") or {}).get("category") != (regle.get("source") or {}).get("intention"):
        out.append(f"categorie_hors_intention regle={rid}")
    if not set((regle.get("source") or {}).get("types") or []) <= set(TYPES):
        out.append(f"type_de_collecte_inconnu regle={rid}")
    return out

regles = modele.get("rules") or []
expect([r.get("id") for r in regles], ["capture-regarder", "capture-apprendre", "capture-extraire"],
       "reason=regles")
for regle in regles:
    errors.extend(f"regle={regle.get('id')} {p}" for p in rule_problemes(regle))

# --- identités : une clé par service, jamais partagée, jamais en clair.
identites = modele.get("identities") or []
expect(sorted(i["service"] for i in identites), ["hermes", "karakeep", "miniflux"], "reason=identites")
cles = [i.get("key") for i in identites]
expect(len(cles), len(set(cles)), "reason=cle_partagee_entre_services")
for identite in identites:
    if any(champ in identite for champ in ("value", "valeur", "token", "secret")):
        errors.append(f"reason=valeur_dans_le_modele service={identite['service']}")

# --- egress : plages refusées déclarées, et tenues par le manifeste cité.
def plages_refusees(chemin):
    """Plages qu'un manifeste refuse : les `except` d'un toCIDRSet couvrant tout l'espace."""
    refus = set()
    for regle in ((load(chemin).get("spec") or {}).get("egress") or []):
        for bloc in regle.get("toCIDRSet") or []:
            if bloc.get("cidr") == "0.0.0.0/0":
                refus.update(str(c) for c in bloc.get("except") or [])
    return refus

for entree in modele.get("egress") or []:
    service, refuse = entree["service"], set(entree.get("refuse_cidr") or [])
    if not PLAGES <= refuse:
        errors.append(f"reason=egress_incomplet service={service}")
    chemin = os.path.join(repo_root, str(entree.get("policy")))
    if not os.path.isfile(chemin):
        errors.append(f"reason=politique_absente service={service}")
        continue
    if entree.get("state") == "applique":
        refuses = plages_refusees(chemin)
        errors.extend(f"reason=plage_non_refusee service={service} cidr={c}"
                      for c in sorted(refuse) if c not in refuses)
    elif not entree.get("reason"):
        errors.append(f"reason=egress_a_aligner_sans_motif service={service}")

# --- refus de capture : URL privées ou porteuses d'un secret.
refus = modele.get("capture_refusal") or {}
schemas = set(refus.get("schemes_allowed") or [])
plages = [ipaddress.ip_network(c) for c in refus.get("cidr_refused") or []]
hotes = {h.lower() for h in refus.get("hosts_refused") or []}
params = {p.lower() for p in refus.get("params_refused") or []}
expect(bool(schemas and plages and params), True, "reason=politique_de_refus_incomplete")
expect(refus.get("userinfo_refused"), True, "reason=identifiants_non_refuses")
expect(bool(hotes), True, "reason=aucun_hote_refuse")

def motif_refus(url):
    """Motif du refus d'une URL de capture, ou None si l'URL est capturable."""
    parts = urllib.parse.urlsplit(str(url))
    if parts.scheme not in schemas:
        return "schema_non_autorise"
    if refus.get("userinfo_refused") and (parts.username or parts.password):
        return "identifiants_dans_url"
    host = (parts.hostname or "").lower()
    if host in hotes:
        return "hote_refuse"
    if any(cle.lower() in params for cle, _ in urllib.parse.parse_qsl(parts.query, keep_blank_values=True)):
        return "parametre_secret"
    try:
        adresse = ipaddress.ip_address(host)
        return "adresse_refusee" if any(adresse in r for r in plages) else None
    except ValueError:
        return None

# --- flux de référence : l'OPML et les listes décrivent les mêmes flux.
opml = ET.parse(os.path.join(config_dir, "flux-reference.opml")).getroot().find("body")
groupes = opml.findall("outline") if opml is not None else []
opml_urls = [(n.get("xmlUrl"), g.get("text")) for g in groupes for n in g.findall("outline")]
urls_listes = [(e.get("url"), s.get("intention")) for s in flux.get("sources") or [] for e in s.get("feeds") or []]
for source in flux.get("sources") or []:
    for entree in source.get("feeds") or []:
        filtre = entree.get("filter") or {}
        if filtre.get("field") != "url":
            errors.append(f"reason=champ_de_filtre_inconnu id={entree.get('id')} field={filtre.get('field')}")
        if not re.search(str(filtre.get("pattern")), str(entree.get("url"))):
            errors.append(f"reason=filtre_ne_selectionne_pas_son_flux url={entree.get('url')}")
for url, intention in opml_urls + urls_listes:
    if motif_refus(url):
        errors.append(f"reason=url_refusee url={url}")
    if intention not in INTENTIONS:
        errors.append(f"reason=intention_inconnue intention={intention} url={url}")
expect(sorted(opml_urls), sorted(urls_listes), "reason=opml_et_listes_desaccord")
expect(sorted({i for _, i in opml_urls + urls_listes}), sorted(INTENTIONS), "reason=intentions_sans_flux")
expect(sorted({s.get("type") for s in flux.get("sources") or []}), sorted(TYPES), "reason=types_incomplets")

# --- fixtures négatives : le refus doit mordre.
for noeud in ET.parse(os.path.join(fixtures_dir, "flux-interdits.opml")).getroot().iter("outline"):
    if noeud.get("xmlUrl") and not motif_refus(noeud.get("xmlUrl")):
        errors.append(f"reason=fixture_url_non_refusee url={noeud.get('xmlUrl')}")
for mutation in ({"mark_read": True}, {"deletes_human_additions": True},
                  {"actions": ["creer_signet_si_absent", "supprimer_signet"]},
                  {"destination": {"service": "karakeep", "category": "apprendre", "list": "inbox"}}):
    copie = dict(regles[0])
    copie.update(mutation)
    if not rule_problemes(copie):
        errors.append(f"reason=mutation_non_refusee mutation={mutation}")

# --- le plan de tests save API/UI est écrit.
doc = open(doc_path, encoding="utf-8").read()
for marqueur in ("Plan de tests save API/UI", "API save", "UI save", "NOT_TESTED", "RUNTIME", "marquage lu automatique"):
    if marqueur not in doc:
        errors.append(f"reason=doc_sans_marqueur marqueur={marqueur}")

if errors:
    for erreur in errors:
        print(f"CONNAISSANCES_CONTRACT=FAIL {erreur}", file=sys.stderr)
    sys.exit(1)
PY

echo "CONNAISSANCES_CONTRACT=PASS STATIC; RUNTIME=NOT_TESTED"
