#!/usr/bin/env python3
"""Diagnostic de disponibilite Polyfin/Jellyfin dans Music Assistant (PRD-158).

Lecture seule : `config/providers` (etat du fournisseur) et `music/item_by_uri` (le titre
demande). Aucune lecture audio, aucun journal brut, aucun contenu de bibliotheque, aucun
secret affiche : la sortie porte sur le mapping attendu et son champ `available`. Le
compteur global de pistes n'est jamais une preuve : il reste a zero meme quand le mapping
est disponible (PRD-97).
Modes : --input FILE (JSON hors ligne {"providers": [...], "item": {...}}) ou --url URL (API MA ;
jeton lu dans --token-env, jamais affiche). Sortie : MA_POLYFIN_AVAILABILITY=<verdict> reason=<raison>.
Verdicts : AVAILABLE, UNAVAILABLE, ABSENT, AMBIGUOUS, PROVIDER_NOT_LOADED, ACCESS_DENIED, ERROR.
"""

import argparse
import json
import os
import sys
import urllib.error
import urllib.request

DOMAIN = "jellyfin"  # domaine MA du fournisseur Jellyfin (Polyfin expose l'API Jellyfin)
TOKEN_ENV = "APP_MA_RECONCILE_TOKEN"
EXIT = {"AVAILABLE": 0, "UNAVAILABLE": 1, "ABSENT": 1, "AMBIGUOUS": 1,
        "PROVIDER_NOT_LOADED": 2, "ACCESS_DENIED": 2, "ERROR": 2}


def instance_of(mapping):
    """Instance de fournisseur d'un mapping (le champ a ete renomme selon les versions de MA)."""
    return next((mapping[key] for key in ("provider_instance", "provider_instance_id")
                 if isinstance(mapping.get(key), str) and mapping[key]), None)


def loaded_instances(providers, domain):
    """-> (instances chargees, raison du refus). Raison vide : le fournisseur est charge."""
    ready, reasons = [], []
    for provider in providers:
        if not isinstance(provider, dict) or provider.get("domain") != domain:
            continue
        if provider.get("last_error"):
            reasons.append("fournisseur_en_erreur")
        elif provider.get("enabled") is False:
            reasons.append("fournisseur_desactive")
        elif str(provider.get("status") or "loaded").lower() != "loaded":
            reasons.append("fournisseur_non_charge")
        else:
            ready.append(provider)
    if not ready:
        return set(), reasons[0] if reasons else "fournisseur_absent"
    return {p["instance_id"] for p in ready if p.get("instance_id")}, ""


def classify(doc, domain=DOMAIN):
    """-> (verdict, raison, mapping attendu, mapping trouve). Fonction pure : aucune sortie."""
    expected = domain
    if not isinstance(doc, dict):
        return "ERROR", "document_invalide", expected, ""
    error = doc.get("error")
    if isinstance(error, dict):
        status = error.get("status")
        verdict = "ACCESS_DENIED" if status in (401, 403) else "ERROR"
        return verdict, f"http_{status}", expected, ""
    providers = doc.get("providers")
    if not isinstance(providers, list):
        return "ERROR", "providers_absents", expected, ""
    instances, why = loaded_instances(providers, domain)
    if why:
        return "PROVIDER_NOT_LOADED", why, expected, ""
    if instances:
        expected = f"{domain}/{','.join(sorted(instances))}"
    item = doc.get("item")
    if item is None:
        return "ABSENT", "item_absent", expected, ""
    if not isinstance(item, dict):
        return "ERROR", "item_invalide", expected, ""
    mappings = item.get("provider_mappings")
    if not isinstance(mappings, list):
        return "AMBIGUOUS", "provider_mappings_absents", expected, ""
    candidates = [m for m in mappings if isinstance(m, dict) and m.get("provider_domain") == domain]
    if instances:
        known = [m for m in candidates if instance_of(m) in instances]
        unknown = [m for m in candidates if instance_of(m) is None]
        if known:
            candidates = known
        elif unknown:
            candidates = unknown  # le mapping ne dit pas son instance : seule piste
        elif candidates:
            return "ABSENT", "mapping_autre_instance", expected, ""
    if not candidates:
        return "ABSENT", "aucun_mapping_attendu", expected, ""
    if len(candidates) > 1:
        return "AMBIGUOUS", "plusieurs_mappings", expected, ""
    mapping = candidates[0]
    ref = f"{domain}/{instance_of(mapping) or '-'}/{mapping.get('item_id', '-')}"
    if "available" not in mapping:
        return "AMBIGUOUS", "available_absent", expected, ref
    value = mapping["available"]
    if not isinstance(value, bool):
        return "AMBIGUOUS", "available_non_booleen", expected, ref
    if value:
        return "AVAILABLE", "available_true", expected, ref
    return "UNAVAILABLE", "available_false", expected, ref


def fetch(base_url, token, command, args):
    """-> reponse JSON de MA, ou {"error": {"status": code}}. Le corps n'est jamais journalise."""
    payload = json.dumps({"command": command, "args": args}).encode()
    request = urllib.request.Request(base_url.rstrip("/") + "/api", data=payload, method="POST",
                                     headers={"Content-Type": "application/json",
                                              "Authorization": "Bearer " + token})
    try:
        # URL de l'operateur (--url) ; le corps lu n'est jamais affiche : regle d'audit B310 sans objet.
        with urllib.request.urlopen(request, timeout=30) as response:  # nosemgrep: dynamic-urllib-use-detected
            return json.loads(response.read() or b"null")
    except urllib.error.HTTPError as error:
        return {"error": {"status": error.code}}
    except (urllib.error.URLError, OSError):
        return {"error": {"status": 0}}
    except ValueError:
        return {"error": {"status": 0, "reason": "reponse_non_json"}}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--input", help="document JSON hors ligne (providers + item)")
    parser.add_argument("--url", help="URL de l'API Music Assistant")
    parser.add_argument("--uri", help="URI du titre (jellyfin://track/<id>)")
    parser.add_argument("--token-env", default=TOKEN_ENV, help="variable d'environnement du jeton")
    args = parser.parse_args(argv)
    if bool(args.input) == bool(args.url):
        parser.error("exactement un de --input ou --url est requis")
    elif args.url and not args.uri:
        parser.error("--uri est requis avec --url")
    token = os.environ.get(args.token_env, "")
    if args.url:
        if not token:
            print(f"MA_POLYFIN_AVAILABILITY=ERROR reason=jeton_absent variable={args.token_env}")
            return EXIT["ERROR"]
        providers = fetch(args.url, token, "config/providers", {})
        item = fetch(args.url, token, "music/item_by_uri", {"uri": args.uri})
        refused = next((r for r in (providers, item) if isinstance(r, dict) and "error" in r), None)
        doc = refused or {"providers": providers, "item": item, "uri": args.uri}
    else:
        try:
            with open(args.input, encoding="utf-8") as handle:
                doc = json.load(handle)
        except (OSError, ValueError) as error:
            reason = "lecture_impossible" if isinstance(error, OSError) else "json_invalide"
            print(f"MA_POLYFIN_AVAILABILITY=ERROR reason={reason}")
            return EXIT["ERROR"]
    verdict, reason, expected, mapping = classify(doc)
    line = f"MA_POLYFIN_AVAILABILITY={verdict} reason={reason} expected={expected}"
    if mapping:
        line += f" mapping={mapping}"
    if isinstance(doc, dict) and doc.get("uri"):
        line += f" uri={doc['uri']}"
    if token:
        line = line.replace(token, "<secret>")
    print(line)
    return EXIT[verdict]


if __name__ == "__main__":
    sys.exit(main())
