#!/usr/bin/env bash
# PLT-813 : contrat statique des connaissances (modèle, flux de référence, règles).
# Lot 1 : modèle figé sur données fictives (trois intentions, cinq états, flux de
# référence OPML + listes, règles de capture Miniflux -> Karakeep idempotentes). Le
# contrat refuse un modèle hors de ce cadre, une URL privée (IPv4 et IPv6), résolue
# vers un nom interne ou servie en redirection, un flux sans règle, une fixture
# incomplète, toute mutation.
set -euo pipefail

racine="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
config="$racine/config/connaissances"; fixtures="$racine/tests/fixtures/connaissances"; doc="$racine/docs/contracts/connaissances-v1.md"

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
PLAGES6 = {"::1/128", "fc00::/7", "fe80::/10", "ff00::/8"}
CLES = {"hermes": None, "karakeep": "APP_KARAKEEP_API_TOKEN", "miniflux": "APP_MINIFLUX_API_TOKEN"}
INVARIANTS = {"idempotency_key": "url+intention", "on_replay": "noop", "scope": "signets_crees_par_la_regle",
              "mark_read": False, "mass_import": False, "deletes_human_additions": False}
ACTIONS_OK = {"creer_signet_si_absent", "ajouter_a_la_liste"}
REFUS = {"dns": {"resolve": "obligatoire", "nom_non_resolu": "refuse", "suffixes_refuses": ["local", "internal"]},
         "redirections": {"suivies": 0, "cible_recontrlee": True},
         "verification": {"points": ["collecte", "chargement", "capture"], "cote": "serveur", "avant_capture": True, "preuve": "T8"}}
charge = lambda chemin: yaml.safe_load(open(chemin, encoding="utf-8"))
sauf = lambda obtenu, attendu, raison: [] if obtenu == attendu else [f"{raison} attendu={attendu} obtenu={obtenu}"]
retirer = lambda liste, valeur: liste.remove(valeur) if valeur in liste else None


def motif_refus(url, refus):
    """Motif de refus d'une URL (libellé du cas), ou None si l'URL est capturable."""
    p = urllib.parse.urlsplit(str(url))
    if p.scheme not in (refus.get("schemes_allowed") or []):
        return "schema"
    if refus.get("userinfo_refused") and (p.username or p.password):
        return "identifiants"
    host = (p.hostname or "").lower()
    if host in {h.lower() for h in (refus.get("hosts_refused") or [])}:
        return f"hote:{host}"
    params = {x.lower() for x in (refus.get("params_refused") or [])}
    if any(cle.lower() in params for cle, _ in urllib.parse.parse_qsl(p.query, keep_blank_values=True)):
        return "parametre"
    suffixes = {s.lower() for s in ((refus.get("dns") or {}).get("suffixes_refuses") or [])}
    interne = next((s for s in suffixes if host == s or host.endswith("." + s)), None)
    if interne:
        return f"dns:{interne}"
    try:
        adresse = ipaddress.ip_address(host)
    except ValueError:
        return None
    return next((f"plage:{c}" for c in (refus.get("cidr_refused") or []) if adresse in ipaddress.ip_network(c)), None)


def p_regle(regle, referentiel):
    """Invariants, actions exactes, destination et référentiel d'une règle de capture."""
    rid = regle.get("id", "<sans-id>")
    out = [f"{champ} regle={rid}" for champ, valeur in INVARIANTS.items() if regle.get(champ) != valeur]
    out += [f"actions_incompletes regle={rid}"] if set(regle.get("actions") or []) != ACTIONS_OK else []
    out += [f"{champ}_inconnu regle={rid}" for bloc, champ, attendus in referentiel
            if (regle.get(bloc) or {}).get(champ) not in attendus]
    out += [f"categorie_hors_intention regle={rid}"] if (regle.get("destination") or {}).get("category") != (regle.get("source") or {}).get("intention") else []
    out += [f"type_de_collecte_inconnu regle={rid}"] if not set((regle.get("source") or {}).get("types") or []) <= set(TYPES) else []
    return out


def controler(m, f):
    """Tous les contrôles du contrat sur un modèle et des listes : la liste des problèmes."""
    out = []
    refus = m.get("capture_refusal") or {}
    etats, categories, regles = m.get("states") or [], m.get("categories") or [], m.get("rules") or []
    out += sauf([i["id"] for i in m["intentions"]], INTENTIONS, "reason=intentions")
    out += sauf([e["id"] for e in etats], ETATS, "reason=etats")
    out += sauf([e["rank"] for e in etats], list(range(len(ETATS))), "reason=rangs")
    out += sauf([e["list"] for e in etats], [e["id"] for e in etats], "reason=liste_etrangere")
    out += sauf(len({e["list"] for e in etats}), len(ETATS), "reason=liste_partagee_entre_etats")
    out += sauf([c["name"] for c in categories], INTENTIONS, "reason=categories")
    out += sauf([c["intention"] for c in categories], [c["name"] for c in categories], "reason=categorie_hors_intention")
    out += sauf([r.get("id") for r in regles], ["capture-regarder", "capture-apprendre", "capture-extraire"], "reason=regles")
    referentiel = [("source", "intention", INTENTIONS), ("destination", "service", ["karakeep"]),
                   ("destination", "category", [c["name"] for c in categories]), ("destination", "list", [e["list"] for e in etats])]
    for regle in regles:
        out += [f"regle={regle.get('id')} {p}" for p in p_regle(regle, referentiel)]
    # Une identité par service : une clé nommée, jamais partagée, un consommateur, un tenant, des scopes.
    identites = m.get("identities") or []
    out += sauf(sorted(i["service"] for i in identites), sorted(SERVICES), "reason=identites")
    for identite in identites:
        out += sauf(identite.get("key", "absente"), CLES[identite["service"]], "reason=cle_hors_service")
        out += sauf([c for c in ("value", "valeur", "token", "secret") if c in identite], [], "reason=valeur_dans_le_modele")
        out += [f"reason=identite_incomplete champ={c}" for c in ("consumer", "tenant", "scopes") if not identite.get(c)]
    # Hermes : aucune clé API, un profil OAuth déjà écrit dans le dépôt.
    hermes = [i for i in identites if i["service"] == "hermes"]
    out += sauf([i.get("state") for i in hermes], ["oauth_existant"], "reason=hermes_sans_profil_oauth")
    out += [f"reason=profil_oauth_absent path={i.get('reference')}" for i in hermes
            if not os.path.isfile(os.path.join(racine, str(i.get("reference"))))]
    # L'egress : les plages déclarées doivent être refusées par la politique appliquée, l'IPv6 aussi.
    egress = m.get("egress") or []
    out += sauf(sorted(e["service"] for e in egress), ["karakeep", "miniflux"], "reason=egress_services")
    for entree in egress:
        service, refuse = entree["service"], set(entree.get("refuse_cidr") or [])
        out += [f"reason=egress_incomplet service={service}"] if not PLAGES <= refuse else []
        chemin = os.path.join(racine, str(entree.get("policy")))
        if not os.path.isfile(chemin):
            out.append(f"reason=politique_absente service={service}")
        elif entree.get("state") == "applique":
            blocs = (charge(chemin).get("spec") or {}).get("egress") or []
            cidr = {bloc.get("cidr"): bloc for b in blocs for bloc in b.get("toCIDRSet") or []}
            out += [f"reason=plage_non_refusee service={service} cidr={c}" for c in sorted(refuse)
                    if c not in (cidr.get("0.0.0.0/0") or {}).get("except") or []]
            out += [f"reason=ipv6_ouvert service={service} cidr={c}" for c in sorted(cidr) if ":" in c]
        elif not entree.get("reason"):
            out.append(f"reason=egress_a_aligner_sans_motif service={service}")
    # Le refus couvre IPv4 et IPv6, la résolution de nom, les redirections et chaque chargement.
    for bloc, attendu in REFUS.items():
        out += sauf(refus.get(bloc), attendu, f"reason=refus_incomplet bloc={bloc}")
    out += sauf(refus.get("userinfo_refused"), True, "reason=identifiants_non_refuses")
    out += sauf(bool(refus.get("hosts_refused")), True, "reason=aucun_hote_refuse")
    out += sauf(bool(refus.get("schemes_allowed")), True, "reason=aucun_schema_refuse")
    out += sauf(PLAGES | PLAGES6 | {"127.0.0.0/8"} <= {str(c) for c in refus.get("cidr_refused") or []}, True, "reason=plages_refusees_incompletes")
    # La capture appliquée : un signet par flux, dans la catégorie de l'intention et la liste de l'état.
    sources = f.get("sources") or []
    out += sauf(sorted({s.get("type") for s in sources}), sorted(TYPES), "reason=types_incomplets")
    capture = []
    for source in sources:
        intention, type_ = source.get("intention"), source.get("type")
        candidats = [r for r in regles if (r.get("source") or {}).get("intention") == intention
                     and type_ in ((r.get("source") or {}).get("types") or [])]
        out += [f"reason=intention_inconnue intention={intention}"] if intention not in INTENTIONS else []
        out += [f"reason=flux_sans_regle_unique intention={intention} type={type_}"] if len(candidats) != 1 else []
        for entree in source.get("feeds") or []:
            filtre = entree.get("filter") or {}
            out += [f"reason=champ_de_filtre_inconnu id={entree.get('id')}"] if filtre.get("field") != "url" else []
            try:
                out += [f"reason=filtre_ne_selectionne_pas_son_flux url={entree.get('url')}"] if not re.search(str(filtre.get("pattern")), str(entree.get("url"))) else []
            except re.error:
                out.append(f"reason=motif_de_filtre_invalide id={entree.get('id')}")
            out += [f"reason=url_refusee url={entree.get('url')}"] if motif_refus(entree.get("url"), refus) else []
            if len(candidats) == 1:
                destination = candidats[0].get("destination") or {}
                capture.append((destination.get("category"), destination.get("list")))
    flux_total = sum(len(s.get("feeds") or []) for s in sources)
    out += sauf(len(capture), flux_total, "reason=capture_incomplete")
    out += sauf(len({e.get("id") for s in sources for e in s.get("feeds") or []}), flux_total, "reason=signet_duplique")
    out += sauf([c for c in {c[0] for c in capture} if c not in INTENTIONS], [], "reason=categorie_hors_intention")
    out += sauf([c for c in {c[1] for c in capture} if c not in {e["list"] for e in etats}], [], "reason=liste_hors_etat")
    # Les deux descriptions des flux de référence concordent, et aucun n'est capturable.
    groupes = ET.parse(os.path.join(config, "flux-reference.opml")).getroot().find("body").findall("outline")
    opml_urls = [(n.get("xmlUrl"), g.get("text")) for g in groupes for n in g.findall("outline")]
    urls_listes = [(e.get("url"), s.get("intention")) for s in sources for e in s.get("feeds") or []]
    for url, intention in opml_urls + urls_listes:
        out += [f"reason=url_refusee url={url}"] if motif_refus(url, refus) else []
        out += [f"reason=intention_inconnue intention={intention} url={url}"] if intention not in INTENTIONS else []
    out += sauf(sorted(opml_urls), sorted(urls_listes), "reason=opml_et_listes_desaccord")
    out += sauf(sorted({i for _, i in opml_urls + urls_listes}), sorted(INTENTIONS), "reason=intentions_sans_flux")
    fx = [n.get("xmlUrl") for n in ET.parse(os.path.join(fixtures, "flux-interdits.opml")).getroot().iter("outline") if n.get("xmlUrl")]
    out += [f"reason=fixture_url_non_refusee url={url}" for url in fx if motif_refus(url, refus) is None]
    attendus = {"schema", "identifiants", "parametre"} | {f"plage:{c}" for c in refus.get("cidr_refused") or []}
    attendus |= {f"hote:{h}" for h in refus.get("hosts_refused") or []} | {f"dns:{s}" for s in (refus.get("dns") or {}).get("suffixes_refuses") or []}
    out += [f"reason=fixture_sans_cas cas={cas}" for cas in sorted(attendus - {motif_refus(u, refus) for u in fx})]
    return out


modele, flux = (charge(os.path.join(config, "modele.yaml")), charge(os.path.join(config, "flux-lists.yaml")))
err += controler(modele, flux)

# Chaque invariant doit mordre : une mutation du modèle ou des listes doit être refusée.
MUTATIONS = [
    ("marquage_lu", lambda c: c["m"]["rules"][0].update(mark_read=True)), ("suppression_humain", lambda c: c["m"]["rules"][0].update(deletes_human_additions=True)),
    ("action_interdite", lambda c: c["m"]["rules"][0].update(actions=["creer_signet_si_absent", "supprimer_signet"])), ("destination_categorie", lambda c: c["m"]["rules"][0]["destination"].update(category="apprendre")),
    ("destination_hors_karakeep", lambda c: c["m"]["rules"][0]["destination"].update(service="hermes")), ("categorie_hors_intention", lambda c: c["m"]["categories"][0].update(intention="apprendre")),
    ("liste_etrangere", lambda c: c["m"]["states"][1].update(list="inbox")), ("cle_hors_service", lambda c: c["m"]["identities"][0].update(key="APP_KARAKEEP_API_TOKEN")),
    ("cle_hermes_introduite", lambda c: c["m"]["identities"][2].update(key="APP_HERMES_API_TOKEN")), ("consommateur_absent", lambda c: c["m"]["identities"][0].pop("consumer", None)),
    ("scopes_absents", lambda c: c["m"]["identities"][0].pop("scopes", None)), ("profil_oauth_absent", lambda c: c["m"]["identities"][2].update(reference="k8s/inexistant.yaml")),
    ("egress_service_manquant", lambda c: c["m"]["egress"].pop(1)), ("egress_plage_manquante", lambda c: retirer(c["m"]["egress"][0]["refuse_cidr"], "169.254.0.0/16")),
    ("refus_schema_ajoute", lambda c: c["m"]["capture_refusal"]["schemes_allowed"].append("http")), ("refus_plage_manquante", lambda c: retirer(c["m"]["capture_refusal"]["cidr_refused"], "127.0.0.0/8")),
    ("refus_ipv6_manquante", lambda c: retirer(c["m"]["capture_refusal"]["cidr_refused"], "fe80::/10")), ("refus_dns_manquant", lambda c: c["m"]["capture_refusal"].pop("dns", None)),
    ("refus_redirection_suivie", lambda c: c["m"]["capture_refusal"].setdefault("redirections", {}).update(suivies=3)), ("refus_verification_reduite", lambda c: c["m"]["capture_refusal"].update(verification=["capture"])),
    ("refus_verification_client", lambda c: c["m"]["capture_refusal"].setdefault("verification", {}).update(cote="client")), ("refus_hote_vide", lambda c: c["m"]["capture_refusal"].update(hosts_refused=[])),
    ("filtre_champ_etranger", lambda c: c["f"]["sources"][0]["feeds"][0]["filter"].update(field="title")), ("filtre_motif_etranger", lambda c: c["f"]["sources"][0]["feeds"][0]["filter"].update(pattern="^https://autre\\.invalid/")),
    ("flux_type_sans_regle", lambda c: c["f"]["sources"][0].update(type="github")),
]
for nom, appliquer in MUTATIONS:
    copie = {"m": copy.deepcopy(modele), "f": copy.deepcopy(flux)}
    appliquer(copie)
    err += [] if controler(copie["m"], copie["f"]) else [f"reason=mutation_non_refusee mutation={nom}"]

# Le plan de tests et les invariants annoncés sont écrits dans le contrat.
doc = open(doc_path, encoding="utf-8").read()
for marqueur in ("Plan de tests save API/UI", "API save", "UI save", "NOT_TESTED", "RUNTIME", "marquage lu", "RFC 1918",
                 "boucle locale", "lien local", "CGNAT", "multicast", "IPv6", "redirection", "serveur", "egress effectif",
                 "OAuth", "PLT-801", "PLT-804", "PLT-814", "PLT-815"):
    if marqueur not in doc:
        err.append(f"reason=doc_sans_marqueur marqueur={marqueur}")

if err:
    sys.exit("\n".join(f"CONNAISSANCES_CONTRACT=FAIL {erreur}" for erreur in err))
PY

echo "CONNAISSANCES_CONTRACT=PASS STATIC; RUNTIME=NOT_TESTED"
