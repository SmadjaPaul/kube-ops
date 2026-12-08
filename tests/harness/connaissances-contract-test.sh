#!/usr/bin/env bash
# PLT-813 : contrat statique des connaissances (lot 1) : le contrat declaratif seul — intentions,
# etats, categories et regles Miniflux vers Karakeep sans lecture automatique, flux de reference
# OPML et listes concordants. La protection d'URL (CIDR, DNS, redirections) n'est pas dans ce lot :
# elle appartient a l'egress ou au serveur, et reste non qualifiee.
set -euo pipefail

racine="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
config="$racine/config/connaissances"; doc="$racine/docs/contracts/connaissances-v1.md"

for chemin in "$config/modele.yaml" "$config/flux-lists.yaml" "$config/flux-reference.opml" "$doc"; do
  [[ -f "$chemin" ]] || { echo "CONNAISSANCES_CONTRACT=FAIL reason=fichier_absent path=$chemin" >&2; exit 1; }
done

python3 -I - "$racine" "$config" "$doc" <<'PY'
import copy, os, re, sys
import xml.etree.ElementTree as ET
import yaml

racine, config, doc_path = sys.argv[1:4]
err = []
INTENTIONS = ["regarder", "apprendre", "extraire"]
ETATS = ["inbox", "a_lire", "a_assimiler", "assimile", "references"]
TYPES = ["rss", "youtube", "github"]
# Les invariants partages : idempotence, rejeu sans effet, aucune lecture automatique, aucun import massif.
INVARIANTS = {"idempotency_key": "url+intention", "on_replay": "noop", "scope": "signets_crees_par_la_regle", "mark_read": False, "mass_import": False, "deletes_human_additions": False}
ACTIONS_OK = {"creer_signet_si_absent", "ajouter_a_la_liste"}
# Chaque regle de capture : intention, types de collecte, categorie et liste attendues.
ATTENDU = {"capture-regarder": ("regarder", ("rss", "youtube"), "regarder", "inbox"), "capture-apprendre": ("apprendre", ("rss", "github"), "apprendre", "a_lire"), "capture-extraire": ("extraire", ("rss",), "extraire", "inbox")}
CAPTURE = {"mecanisme": "integration_native_miniflux_karakeep", "lecture_automatique": False, "jeton_api_cree": "aucun"}
HERMES = {"profil_oauth": "k8s/infrastructure/auth/authentik/extra/blueprints/apps-hermes-personal.yaml", "jeton_api": "aucun"}
charge = lambda chemin: yaml.safe_load(open(chemin, encoding="utf-8"))
sauf = lambda obtenu, attendu, raison: [] if obtenu == attendu else [f"{raison} attendu={attendu} obtenu={obtenu}"]

def p_regle(regle, referentiel):  # invariants, actions exactes, destination et referentiel
    rid = regle.get("id", "<sans-id>")
    out = [f"{champ} regle={rid}" for champ, valeur in INVARIANTS.items() if regle.get(champ) != valeur]
    out += [f"actions_incompletes regle={rid}"] if set(regle.get("actions") or []) != ACTIONS_OK else []
    out += [f"{champ}_inconnu regle={rid}" for bloc, champ, attendus in referentiel if (regle.get(bloc) or {}).get(champ) not in attendus]
    out += ([f"categorie_hors_intention regle={rid}"] if (regle.get("destination") or {}).get("category") != (regle.get("source") or {}).get("intention") else []) + ([f"type_de_collecte_inconnu regle={rid}"] if not set((regle.get("source") or {}).get("types") or []) <= set(TYPES) else [])
    return out

def controler(m, f):  # tous les controles du contrat sur un modele et des listes
    out = []
    etats, categories, regles = m.get("states") or [], m.get("categories") or [], m.get("rules") or []
    out += sauf([i["id"] for i in m["intentions"]], INTENTIONS, "reason=intentions")
    out += sauf([e["id"] for e in etats], ETATS, "reason=etats")
    out += sauf([e["rank"] for e in etats], list(range(len(ETATS))), "reason=rangs")
    out += sauf([e["list"] for e in etats], [e["id"] for e in etats], "reason=liste_etrangere")
    out += sauf([c["name"] for c in categories], INTENTIONS, "reason=categories")
    out += sauf([c["intention"] for c in categories], [c["name"] for c in categories], "reason=categorie_hors_intention")
    out += sauf([r.get("id") for r in regles], ["capture-regarder", "capture-apprendre", "capture-extraire"], "reason=regles")
    referentiel = [("source", "intention", INTENTIONS), ("destination", "service", ["karakeep"]),
                   ("destination", "category", [c["name"] for c in categories]), ("destination", "list", [e["list"] for e in etats])]
    for regle in regles:
        out += [f"regle={regle.get('id')} {p}" for p in p_regle(regle, referentiel)]
        out += [f"reason=regle_inattendue regle={regle.get('id')}"] if tuple([(regle.get("source") or {}).get("intention"), tuple((regle.get("source") or {}).get("types") or []), (regle.get("destination") or {}).get("category"), (regle.get("destination") or {}).get("list")]) != ATTENDU.get(regle.get("id")) else []
    # La capture passe par l'integration native Miniflux vers Karakeep, sans jeton ni lecture automatique.
    capture = m.get("capture") or {}
    out += sauf(sorted(capture.keys()), sorted(CAPTURE), "reason=capture_incomplete")
    out += sauf({k: capture.get(k) for k in CAPTURE}, CAPTURE, "reason=capture_non_native")
    hermes = m.get("hermes") or {}
    out += sauf(sorted(hermes.keys()), sorted(HERMES), "reason=hermes_incomplet")
    out += sauf(hermes.get("jeton_api"), "aucun", "reason=jeton_hermes_autorise")
    profil = str(hermes.get("profil_oauth") or "")
    out += [f"reason=profil_oauth_absent path={profil}"] if not os.path.isfile(os.path.join(racine, profil)) else []
    # Les flux : un filtre sur le champ url, une regle unique par intention et type, un signet par flux.
    sources = f.get("sources") or []
    out += sauf(sorted({s.get("type") for s in sources}), sorted(TYPES), "reason=types_incomplets")
    flux_urls = [(s.get("intention"), e.get("url")) for s in sources for e in s.get("feeds") or []]
    captures = []
    for source in sources:
        intention, type_ = source.get("intention"), source.get("type")
        out += [f"reason=intention_inconnue intention={intention}"] if intention not in INTENTIONS else []
        candidats = [r for r in regles if (r.get("source") or {}).get("intention") == intention and type_ in ((r.get("source") or {}).get("types") or [])]
        for entree in source.get("feeds") or []:
            filtre = entree.get("filter") or {}
            out += [f"reason=champ_de_filtre_inconnu id={entree.get('id')}"] if filtre.get("field") != "url" else []
            try:
                out += [f"reason=filtre_ne_selectionne_pas_son_flux url={entree.get('url')}"] if not re.search(str(filtre.get("pattern")), str(entree.get("url"))) else []
                out += [f"reason=filtre_trop_large id={entree.get('id')}"] if any(i != intention and re.search(str(filtre.get("pattern")), str(u)) for i, u in flux_urls) else []
            except re.error: out.append(f"reason=motif_de_filtre_invalide id={entree.get('id')}")
            if len(candidats) != 1:
                out.append(f"reason=flux_sans_regle_unique intention={intention} type={type_} url={entree.get('url')}")
            else:
                destination = candidats[0].get("destination") or {}
                captures.append((destination.get("category"), destination.get("list")))
    flux_total = sum(len(s.get("feeds") or []) for s in sources)
    out += sauf(len(captures), flux_total, "reason=flux_sans_capture")
    out += sauf(len({e.get("id") for s in sources for e in s.get("feeds") or []}), flux_total, "reason=signet_duplique")
    out += sauf([c for c in {c[0] for c in captures} if c not in INTENTIONS], [], "reason=categorie_hors_intention")
    out += sauf([c for c in {c[1] for c in captures} if c not in {e["list"] for e in etats}], [], "reason=liste_hors_etat")
    # Les deux descriptions des flux de reference concordent, et chaque flux a sa regle unique.
    groupes = ET.parse(os.path.join(config, "flux-reference.opml")).getroot().find("body").findall("outline")
    opml_urls = [(n.get("xmlUrl"), g.get("text"), n.get("type")) for g in groupes for n in g.findall("outline")]
    urls_listes = [(e.get("url"), s.get("intention"), s.get("type")) for s in sources for e in s.get("feeds") or []]
    for url, intention, type_ in opml_urls + urls_listes:
        out += [f"reason=intention_inconnue intention={intention} url={url}"] if intention not in INTENTIONS else []
        uniques = [r for r in regles if (r.get("source") or {}).get("intention") == intention and type_ in ((r.get("source") or {}).get("types") or [])]
        out += [f"reason=flux_sans_regle_unique intention={intention} type={type_} url={url}"] if len(uniques) != 1 else []
    out += sauf(sorted(opml_urls), sorted(urls_listes), "reason=opml_et_listes_desaccord")
    out += sauf(sorted({i for _, i, _ in opml_urls + urls_listes}), sorted(INTENTIONS), "reason=intentions_sans_flux")
    return out

modele, flux = (charge(os.path.join(config, "modele.yaml")), charge(os.path.join(config, "flux-lists.yaml")))
err += controler(modele, flux)

# Chaque invariant doit mordre : une mutation doit etre refusee par le controle qui la doit, pas par un hasard.
MUTATIONS = [
    ("marquage_lu", "mark_read", lambda c: c["m"]["rules"][0].update(mark_read=True)), ("suppression_humain", "deletes_human_additions", lambda c: c["m"]["rules"][0].update(deletes_human_additions=True)),
    ("import_massif", "mass_import", lambda c: c["m"]["rules"][0].update(mass_import=True)), ("rejeu_non_idempotent", "on_replay", lambda c: c["m"]["rules"][0].update(on_replay="refuse")),
    ("cle_idempotence", "idempotency_key", lambda c: c["m"]["rules"][0].update(idempotency_key="url")), ("action_interdite", "actions_incompletes", lambda c: c["m"]["rules"][0].update(actions=["creer_signet_si_absent", "supprimer_signet"])),
    ("regle_absente", "flux_sans_capture", lambda c: c["m"]["rules"].pop(0)),
    ("destination_hors_karakeep", "service_inconnu", lambda c: c["m"]["rules"][0]["destination"].update(service="hermes")), ("categorie_hors_intention", "categorie_hors_intention", lambda c: c["m"]["rules"][0]["destination"].update(category="apprendre")),
    ("regle_intention_changee", "regle_inattendue", lambda c: c["m"]["rules"][0]["source"].update(intention="apprendre")), ("liste_hors_etat", "liste_hors_etat", lambda c: c["m"]["rules"][0]["destination"].update(list="inconnue")),
    ("type_de_collecte_inconnu", "type_de_collecte_inconnu", lambda c: c["m"]["rules"][0]["source"].update(types=["rss", "ftp"])), ("intention_modifiee", "intentions", lambda c: c["m"]["intentions"][0].update(id="autre")),
    ("etat_modifie", "etats", lambda c: c["m"]["states"][0].update(id="autre")), ("rang_modifie", "rangs", lambda c: c["m"]["states"][0].update(rank=2)), ("liste_etrangere", "liste_etrangere", lambda c: c["m"]["states"][1].update(list="inbox")),
    ("categorie_modifiee", "categories", lambda c: c["m"]["categories"][0].update(name="autre")), ("lecture_automatique", "capture_non_native", lambda c: c["m"]["capture"].update(lecture_automatique=True)),
    ("mecanisme_non_natif", "capture_non_native", lambda c: c["m"]["capture"].update(mecanisme="collecteur_propre")), ("jeton_cree", "capture_non_native", lambda c: c["m"]["capture"].update(jeton_api_cree="APP_MINIFLUX_API_TOKEN")),
    ("capture_incomplete", "capture_incomplete", lambda c: c["m"]["capture"].pop("lecture_automatique")), ("jeton_hermes", "jeton_hermes_autorise", lambda c: c["m"]["hermes"].update(jeton_api="APP_HERMES_API_TOKEN")),
    ("profil_oauth_absent", "profil_oauth_absent", lambda c: c["m"]["hermes"].update(profil_oauth="k8s/inexistant.yaml")), ("hermes_incomplet", "hermes_incomplet", lambda c: c["m"]["hermes"].pop("profil_oauth")),
    ("filtre_champ_etranger", "champ_de_filtre_inconnu", lambda c: c["f"]["sources"][0]["feeds"][0]["filter"].update(field="title")), ("filtre_motif_etranger", "filtre_ne_selectionne_pas_son_flux", lambda c: c["f"]["sources"][0]["feeds"][0]["filter"].update(pattern="^https://autre\\.invalid/")),
    ("filtre_trop_large", "filtre_trop_large", lambda c: c["f"]["sources"][0]["feeds"][0]["filter"].update(pattern="^https://")), ("flux_type_sans_regle", "flux_sans_regle_unique", lambda c: c["f"]["sources"][0].update(type="github")),
    ("source_type_inconnu", "types_incomplets", lambda c: c["f"]["sources"][1].update(type="ftp")), ("intention_inconnue", "intention_inconnue", lambda c: c["f"]["sources"][0].update(intention="inconnue")),
    ("signet_duplique", "signet_duplique", lambda c: c["f"]["sources"][0]["feeds"][1].update(id=c["f"]["sources"][0]["feeds"][0]["id"])), ("opml_desaccord", "opml_et_listes_desaccord", lambda c: c["f"]["sources"][0]["feeds"][0].update(url="https://rss.invalid/regarder/autre.xml")),
]
for nom, attendre, appliquer in MUTATIONS:
    copie = {"m": copy.deepcopy(modele), "f": copy.deepcopy(flux)}
    appliquer(copie)
    constats = controler(copie["m"], copie["f"])
    err += [] if constats and attendre in " ".join(constats) else [f"reason=mutation_non_refusee mutation={nom}"]

# Le plan de tests et les invariants annonces sont ecrits dans le contrat.
doc = open(doc_path, encoding="utf-8").read()
for marqueur in ("Plan de tests save API/UI", "API save", "UI save", "NOT_TESTED", "RUNTIME", "marquage lu", "OAuth", "intégration native", "non qualifiée", "CIDR", "DNS", "redirections", "egress", "serveur", "Reste (lot 2)", "PLT-801", "PLT-804", "PLT-814", "PLT-815"):
    err += [f"reason=doc_sans_marqueur marqueur={marqueur}"] if marqueur not in doc else []

if err:
    sys.exit("\n".join(f"CONNAISSANCES_CONTRACT=FAIL {erreur}" for erreur in err))
PY

echo "CONNAISSANCES_CONTRACT=PASS STATIC; RUNTIME=NOT_TESTED"
