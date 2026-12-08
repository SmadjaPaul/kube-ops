#!/usr/bin/env bash
# PLT-813 : contrat statique des connaissances (modèle, flux de référence, règles).
# Lot 1 : modèle figé sur données fictives (trois intentions, cinq états, flux de
# référence OPML + listes, règles de capture Miniflux -> Karakeep idempotentes). Le
# contrat refuse un modèle hors de ce cadre, une URL privée ou porteuse d'un secret,
# un flux sans règle de sa même intention, une fixture incomplète, toute mutation.
set -euo pipefail

racine="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
config="$racine/config/connaissances"
fixtures="$racine/tests/fixtures/connaissances"
doc="$racine/docs/contracts/connaissances-v1.md"

for chemin in "$config/modele.yaml" "$config/flux-lists.yaml" "$config/flux-reference.opml" "$doc"; do
  [[ -f "$chemin" ]] || { echo "CONNAISSANCES_CONTRACT=FAIL reason=fichier_absent path=$chemin" >&2; exit 1; }
done

python3 -I - "$racine" "$config" "$fixtures" "$doc" <<'PY'
import copy, ipaddress, os, re, sys, urllib.parse
import xml.etree.ElementTree as ET
import yaml

racine, config, fixtures, doc_path = sys.argv[1:5]
err = []
INTENTIONS = ["regarder", "apprendre", "extraire"]
ETATS = ["inbox", "a_lire", "a_assimiler", "assimile", "references"]
TYPES = ["rss", "youtube", "github"]
SERVICES = ["hermes", "karakeep", "miniflux"]
PLAGES = {"10.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/4"}
CLES = {"hermes": "APP_HERMES_API_TOKEN", "karakeep": "APP_KARAKEEP_API_TOKEN", "miniflux": "APP_MINIFLUX_API_TOKEN"}
INVARIANTS = {"idempotency_key": "url+intention", "on_replay": "noop", "scope": "signets_crees_par_la_regle",
              "mark_read": False, "mass_import": False, "deletes_human_additions": False}
ACTIONS_OK = {"creer_signet_si_absent", "ajouter_a_la_liste"}
charge = lambda chemin: yaml.safe_load(open(chemin, encoding="utf-8"))

def sauf(obtenu, attendu, raison):
    """Problème si l'obtenu diffère de l'attendu."""
    return [] if obtenu == attendu else [f"{raison} attendu={attendu} obtenu={obtenu}"]

def politique(m):
    """Politique de refus du modèle : schémas, hôtes, paramètres, plages, identifiants."""
    r = m.get("capture_refusal") or {}
    return (set(r.get("schemes_allowed") or []), {h.lower() for h in r.get("hosts_refused") or []},
            {p.lower() for p in r.get("params_refused") or []}, [ipaddress.ip_network(c) for c in r.get("cidr_refused") or []],
            bool(r.get("userinfo_refused")))

def motif_refus(url, pol):
    """Motif de refus d'une URL (libellé du cas), ou None si l'URL est capturable."""
    schemas, hotes, params, ranges, userinfo = pol
    p = urllib.parse.urlsplit(str(url))
    if p.scheme not in schemas:
        return "schema"
    if userinfo and (p.username or p.password):
        return "identifiants"
    host = (p.hostname or "").lower()
    if host in hotes:
        return f"hote:{host}"
    if any(cle.lower() in params for cle, _ in urllib.parse.parse_qsl(p.query, keep_blank_values=True)):
        return "parametre"
    try:
        adresse = ipaddress.ip_address(host)
    except ValueError:
        return None
    return next((f"plage:{c}" for c in ranges if adresse in c), None)

def p_regle(regle, referentiel):
    """Invariants, actions exactes, destination et référentiel d'une règle de capture."""
    out, rid = [], regle.get("id", "<sans-id>")
    for champ, valeur in INVARIANTS.items():
        if regle.get(champ) != valeur:
            out.append(f"{champ} regle={rid}")
    if set(regle.get("actions") or []) != ACTIONS_OK:
        out.append(f"actions_incompletes regle={rid}")
    for bloc, champ, attendus in referentiel:
        if (regle.get(bloc) or {}).get(champ) not in attendus:
            out.append(f"{champ}_inconnu regle={rid}")
    if (regle.get("destination") or {}).get("category") != (regle.get("source") or {}).get("intention"):
        out.append(f"categorie_hors_intention regle={rid}")
    if not set((regle.get("source") or {}).get("types") or []) <= set(TYPES):
        out.append(f"type_de_collecte_inconnu regle={rid}")
    return out

def controler(m, f):
    """Tous les contrôles du contrat sur un modèle et des listes : la liste des problèmes."""
    out = []
    pol = politique(m)
    etats, categories, regles = m.get("states") or [], m.get("categories") or [], m.get("rules") or []
    out += sauf([i["id"] for i in m["intentions"]], INTENTIONS, "reason=intentions")
    out += sauf([e["id"] for e in etats], ETATS, "reason=etats")
    out += sauf([e["rank"] for e in etats], list(range(len(ETATS))), "reason=rangs")
    out += sauf([e["list"] for e in etats], [e["id"] for e in etats], "reason=liste_etrangere")
    out += sauf(len({e["list"] for e in etats}), len(ETATS), "reason=liste_partagee_entre_etats")
    out += sauf([c["name"] for c in categories], INTENTIONS, "reason=categories")
    out += sauf([c["intention"] for c in categories], [c["name"] for c in categories], "reason=categorie_hors_intention")
    out += sauf([r.get("id") for r in regles], ["capture-regarder", "capture-apprendre", "capture-extraire"],
                "reason=regles")
    referentiel = [("source", "intention", INTENTIONS), ("destination", "service", ["karakeep"]),
                   ("destination", "category", [c["name"] for c in categories]), ("destination", "list", [e["list"] for e in etats])]
    for regle in regles:
        out += [f"regle={regle.get('id')} {p}" for p in p_regle(regle, referentiel)]
    identites = m.get("identities") or []
    out += sauf(sorted(i["service"] for i in identites), sorted(SERVICES), "reason=identites")
    for identite in identites:
        out += sauf(identite.get("key"), CLES[identite["service"]], "reason=cle_hors_service")
        out += sauf([c for c in ("value", "valeur", "token", "secret") if c in identite], [], "reason=valeur_dans_le_modele")
    egress = m.get("egress") or []
    out += sauf(sorted(e["service"] for e in egress), ["karakeep", "miniflux"], "reason=egress_services")
    for entree in egress:
        service, refuse = entree["service"], set(entree.get("refuse_cidr") or [])
        if not PLAGES <= refuse:
            out.append(f"reason=egress_incomplet service={service}")
        chemin = os.path.join(racine, str(entree.get("policy")))
        if not os.path.isfile(chemin):
            out.append(f"reason=politique_absente service={service}")
        elif entree.get("state") == "applique":
            refuses = {str(c) for b in ((charge(chemin).get("spec") or {}).get("egress") or [])
                       for bloc in b.get("toCIDRSet") or [] if bloc.get("cidr") == "0.0.0.0/0"
                       for c in bloc.get("except") or []}
            out += [f"reason=plage_non_refusee service={service} cidr={c}" for c in sorted(refuse) if c not in refuses]
        elif not entree.get("reason"):
            out.append(f"reason=egress_a_aligner_sans_motif service={service}")
    refus = m.get("capture_refusal") or {}
    out += sauf(pol[0], {"https"}, "reason=schemes_non_autorises")
    out += sauf(bool(pol[0] and pol[3] and pol[2]), True, "reason=politique_de_refus_incomplete")
    out += sauf(refus.get("userinfo_refused"), True, "reason=identifiants_non_refuses")
    out += sauf(bool(pol[1]), True, "reason=aucun_hote_refuse")
    out += sauf(PLAGES | {"127.0.0.0/8"} <= {str(c) for c in pol[3]}, True, "reason=plages_refusees_incompletes")
    sources = f.get("sources") or []
    out += sauf(sorted({s.get("type") for s in sources}), sorted(TYPES), "reason=types_incomplets")
    for source in sources:
        intention, type_ = source.get("intention"), source.get("type")
        couvert = any((r.get("source") or {}).get("intention") == intention and type_ in ((r.get("source") or {}).get("types") or []) for r in regles)
        if intention not in INTENTIONS:
            out.append(f"reason=intention_inconnue intention={intention}")
        elif not couvert:
            out.append(f"reason=flux_sans_regle intention={intention} type={type_}")
        for entree in source.get("feeds") or []:
            filtre = entree.get("filter") or {}
            if filtre.get("field") != "url":
                out.append(f"reason=champ_de_filtre_inconnu id={entree.get('id')}")
            try:
                if not re.search(str(filtre.get("pattern")), str(entree.get("url"))):
                    out.append(f"reason=filtre_ne_selectionne_pas_son_flux url={entree.get('url')}")
            except re.error:
                out.append(f"reason=motif_de_filtre_invalide id={entree.get('id')}")
            if motif_refus(entree.get("url"), pol):
                out.append(f"reason=url_refusee url={entree.get('url')}")
    groupes = ET.parse(os.path.join(config, "flux-reference.opml")).getroot().find("body").findall("outline")
    opml_urls = [(n.get("xmlUrl"), g.get("text")) for g in groupes for n in g.findall("outline")]
    urls_listes = [(e.get("url"), s.get("intention")) for s in sources for e in s.get("feeds") or []]
    for url, intention in opml_urls + urls_listes:
        if motif_refus(url, pol):
            out.append(f"reason=url_refusee url={url}")
        if intention not in INTENTIONS:
            out.append(f"reason=intention_inconnue intention={intention} url={url}")
    out += sauf(sorted(opml_urls), sorted(urls_listes), "reason=opml_et_listes_desaccord")
    out += sauf(sorted({i for _, i in opml_urls + urls_listes}), sorted(INTENTIONS), "reason=intentions_sans_flux")
    fx = [n.get("xmlUrl") for n in ET.parse(os.path.join(fixtures, "flux-interdits.opml")).getroot().iter("outline") if n.get("xmlUrl")]
    out += [f"reason=fixture_url_non_refusee url={url}" for url in fx if motif_refus(url, pol) is None]
    attendus = {"schema", "identifiants", "parametre"} | {f"plage:{c}" for c in pol[3]} | {f"hote:{h}" for h in pol[1]}
    out += [f"reason=fixture_sans_cas cas={cas}" for cas in sorted(attendus - {motif_refus(u, pol) for u in fx})]
    return out

modele, flux = (charge(os.path.join(config, "modele.yaml")), charge(os.path.join(config, "flux-lists.yaml")))
err += controler(modele, flux)

# Chaque invariant doit mordre : une mutation du modèle ou des listes doit être refusée.
MUTATIONS = [
    ("marquage_lu", lambda c: c["m"]["rules"][0].update(mark_read=True)),
    ("suppression_humain", lambda c: c["m"]["rules"][0].update(deletes_human_additions=True)),
    ("action_interdite", lambda c: c["m"]["rules"][0].update(actions=["creer_signet_si_absent", "supprimer_signet"])),
    ("destination_categorie", lambda c: c["m"]["rules"][0]["destination"].update(category="apprendre")),
    ("destination_hors_karakeep", lambda c: c["m"]["rules"][0]["destination"].update(service="hermes")),
    ("categorie_hors_intention", lambda c: c["m"]["categories"][0].update(intention="apprendre")),
    ("liste_etrangere", lambda c: c["m"]["states"][1].update(list="inbox")),
    ("cle_hors_service", lambda c: c["m"]["identities"][0].update(key="APP_KARAKEEP_API_TOKEN")),
    ("egress_service_manquant", lambda c: c["m"]["egress"].pop(1)),
    ("egress_plage_manquante", lambda c: c["m"]["egress"][0]["refuse_cidr"].remove("169.254.0.0/16")),
    ("refus_schema_ajoute", lambda c: c["m"]["capture_refusal"]["schemes_allowed"].append("http")),
    ("refus_plage_manquante", lambda c: c["m"]["capture_refusal"]["cidr_refused"].remove("127.0.0.0/8")),
    ("refus_hote_vide", lambda c: c["m"]["capture_refusal"].update(hosts_refused=[])),
    ("filtre_champ_etranger", lambda c: c["f"]["sources"][0]["feeds"][0]["filter"].update(field="title")),
    ("filtre_motif_etranger", lambda c: c["f"]["sources"][0]["feeds"][0]["filter"].update(pattern="^https://autre\\.invalid/")),
    ("flux_type_sans_regle", lambda c: c["f"]["sources"][0].update(type="github")),
]
for nom, appliquer in MUTATIONS:
    copie = {"m": copy.deepcopy(modele), "f": copy.deepcopy(flux)}
    appliquer(copie)
    err += [] if controler(copie["m"], copie["f"]) else [f"reason=mutation_non_refusee mutation={nom}"]

# Le plan de tests et les invariants annoncés sont écrits dans le contrat.
doc = open(doc_path, encoding="utf-8").read()
for marqueur in ("Plan de tests save API/UI", "API save", "UI save", "NOT_TESTED", "RUNTIME", "marquage lu",
                 "RFC 1918", "boucle locale", "lien local", "CGNAT", "multicast"):
    if marqueur not in doc:
        err.append(f"reason=doc_sans_marqueur marqueur={marqueur}")

if err:
    sys.exit("\n".join(f"CONNAISSANCES_CONTRACT=FAIL {erreur}" for erreur in err))
PY

echo "CONNAISSANCES_CONTRACT=PASS STATIC; RUNTIME=NOT_TESTED"
