#!/usr/bin/env python3
"""Diagnostic de disponibilite Polyfin/Jellyfin dans Music Assistant (PRD-158).

Lecture seule (`config/providers`, `music/item_by_uri`) : aucune lecture audio, aucun journal
brut, aucun contenu de bibliotheque, aucun secret affiche. La sortie ne porte que des
categories constantes et l'identifiant d'instance qualifie par l'operateur (`--instance`,
identifiant borne non secret) : ni uri, ni item_id, ni instance lue dans l'API, ni code HTTP.
MA n'expose pas les valeurs stockees : instance <-> Polyfin est une attente Git, pas une preuve.
Verdict API_KEY_LEAK : le mapping porte un jeton Jellyfin (`api_key`/`apiKey`) dans son URL ;
MA 2.10.x le rendait ainsi, MA 2.11.1 non (PRD-98). La valeur n'est jamais lue ni reemise.
Ce verdict passe avant l'etat du fournisseur : une erreur de chargement, un statut non
prouve ou un fournisseur absent ne masquent pas une fuite.
Sortie : MA_POLYFIN_AVAILABILITY=<verdict> reason=<categorie> instance=<id>.
"""

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

DOMAIN = "jellyfin"  # domaine MA du fournisseur Jellyfin (Polyfin expose l'API Jellyfin)
TOKEN_ENV = "APP_MA_RECONCILE_TOKEN"
INSTANCE_RE = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\Z")  # identifiant borne, non secret
ALLOWED_HOST = "music.smadja.dev"  # route Music Assistant (Gateway interne, TLS)
LOOPBACK = ("127.0.0.1", "::1", "localhost")  # mode hors ligne : faux serveur local
DEFAULT_DESIRED = os.path.join(os.path.dirname(__file__), "..", "k8s", "applications", "automation", "music-assistant", "reconcile", "desired.json")
EXIT = {"AVAILABLE": 0, "UNAVAILABLE": 1, "ABSENT": 1, "AMBIGUOUS": 1, "API_KEY_LEAK": 1, "PROVIDER_NOT_LOADED": 2, "ACCESS_DENIED": 2, "ERROR": 2}


class RedirectRefused(Exception):
    """Redirection vers une autre origine : le Bearer ne doit pas y partir."""


def field_of(entry, keys):
    """Premier champ texte non vide parmi `keys` (le nom du champ change selon les versions de MA)."""
    return next((entry[key] for key in keys if isinstance(entry.get(key), str) and entry[key]), None)


def carries_api_key(url):
    """Vrai si l'URL porte un jeton Jellyfin (`api_key`/`apiKey`) : seule sa presence est lue."""
    if not isinstance(url, str):
        return False
    query = urllib.parse.urlsplit(url).query
    return any(key.lower() in ("api_key", "apikey") for key, _ in urllib.parse.parse_qsl(query, keep_blank_values=True))


def leaked_mapping(doc, instance):
    """Vrai si un mapping de l'instance attendue porte un jeton dans son URL (valeur jamais lue)."""
    item = doc.get("item")
    if not isinstance(item, dict):
        return False
    mappings = item.get("provider_mappings")
    if not isinstance(mappings, list):
        return False
    return any(isinstance(m, dict) and m.get("provider_domain") == DOMAIN
               and field_of(m, ("provider_instance", "provider_instance_id")) == instance
               and carries_api_key(m.get("url"))
               for m in mappings)


class SameOriginRedirect(urllib.request.HTTPRedirectHandler):
    """N'autorise que les redirections de meme origine (le Bearer ne suit pas)."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        here, there = urllib.parse.urlsplit(req.full_url), urllib.parse.urlsplit(newurl)
        if (here.scheme, here.hostname, here.port) != (there.scheme, there.hostname, there.port):
            raise RedirectRefused()
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def classify(doc, instance):
    """-> (verdict, categorie). Fonction pure : aucun contenu lu n'est reemis."""
    if not isinstance(doc, dict):
        return "ERROR", "document_invalide"
    error = doc.get("error")
    if isinstance(error, dict):  # le code n'est pas reemis : une categorie constante suffit
        return ("ACCESS_DENIED", "acces_refuse") if error.get("status") in (401, 403) else ("ERROR", "erreur_http")
    providers = doc.get("providers")
    if not isinstance(providers, list):
        return "ERROR", "providers_absents"
    matching = [p for p in providers if isinstance(p, dict) and p.get("domain") == DOMAIN
                and field_of(p, ("instance_id", "provider_instance")) == instance]
    # PRD-98 : la fuite passe avant l'etat du fournisseur. Une erreur de chargement ou
    # un statut non prouve ne doit pas masquer un jeton present dans le mapping.
    if leaked_mapping(doc, instance):
        return "API_KEY_LEAK", "api_key_dans_provider_mapping"
    if not matching:
        return "PROVIDER_NOT_LOADED", "instance_absente"
    if len(matching) > 1:
        return "AMBIGUOUS", "instance_ambigue"
    provider = matching[0]
    if provider.get("last_error"):
        return "PROVIDER_NOT_LOADED", "fournisseur_en_erreur"
    if provider.get("enabled") is False:
        return "PROVIDER_NOT_LOADED", "fournisseur_desactive"
    status = provider.get("status")  # le statut doit etre prouve : absent ne vaut pas 'loaded'
    if not isinstance(status, str) or status.strip().lower() != "loaded":
        return "PROVIDER_NOT_LOADED", "statut_non_prouve"
    item = doc.get("item")
    if not isinstance(item, dict):
        return ("ABSENT", "item_absent") if item is None else ("ERROR", "item_invalide")
    mappings = item.get("provider_mappings")
    if not isinstance(mappings, list):
        return "AMBIGUOUS", "provider_mappings_absents"
    candidates = [m for m in mappings if isinstance(m, dict) and m.get("provider_domain") == DOMAIN]
    if any(field_of(m, ("provider_instance", "provider_instance_id")) is None for m in candidates):
        return "AMBIGUOUS", "instance_absente_du_mapping"  # le mapping ne dit pas son instance
    exact = [m for m in candidates if field_of(m, ("provider_instance", "provider_instance_id")) == instance]
    if not exact:
        return "ABSENT", "aucun_mapping_attendu"
    if len(exact) > 1:
        return "AMBIGUOUS", "plusieurs_mappings"
    value = exact[0].get("available")
    if not isinstance(value, bool):
        return "AMBIGUOUS", "available_absent" if value is None else "available_non_booleen"
    return ("AVAILABLE", "available_true") if value else ("UNAVAILABLE", "available_false")


def instance_problem(path, instance):
    try:
        with open(path, encoding="utf-8") as handle:
            providers = json.load(handle).get("providers")
        matches = [p for p in providers if isinstance(p, dict) and p.get("domain") == DOMAIN]
        value = matches[0].get("expected_instance_id") if len(matches) == 1 else None
    except (OSError, ValueError, TypeError, AttributeError):
        value = None
    if not isinstance(value, str) or not INSTANCE_RE.fullmatch(value):
        return "instance_attendue_absente"
    return None if value == instance else "instance_non_attendue"


def fetch(base_url, token, command, args):
    """-> (document JSON, categorie d'erreur). Le corps lu n'est jamais journalise."""
    payload = json.dumps({"command": command, "args": args}).encode()
    request = urllib.request.Request(base_url.rstrip("/") + "/api", data=payload, method="POST",
                                     headers={"Content-Type": "application/json",
                                              "Authorization": "Bearer " + token})
    urllib.request.install_opener(urllib.request.build_opener(SameOriginRedirect))
    try:
        # URL de l'operateur : HTTPS, hote autorise, redirection de meme origine seulement.
        with urllib.request.urlopen(request, timeout=30) as response:  # nosemgrep: dynamic-urllib-use-detected
            return json.loads(response.read() or b"null"), None
    except urllib.error.HTTPError as error:
        return None, "acces_refuse" if error.code in (401, 403) else "erreur_http"
    except RedirectRefused:
        return None, "redirection_interdite"
    except (urllib.error.URLError, OSError):
        return None, "erreur_reseau"
    except ValueError:
        return None, "reponse_non_json"


def read(args):
    """-> (verdict, categorie) : mode hors ligne (--input) ou lecture de l'API (--url)."""
    if args.input:
        problem = instance_problem(args.desired, args.instance)
        if problem:
            return "AMBIGUOUS", problem
        try:
            with open(args.input, encoding="utf-8") as handle:
                return classify(json.load(handle), args.instance)
        except (OSError, ValueError) as error:
            return "ERROR", "lecture_impossible" if isinstance(error, OSError) else "json_invalide"
    try:
        parts = urllib.parse.urlsplit(args.url)
        host = (parts.hostname or "").lower()
        port = parts.port
    except ValueError:
        return "ERROR", "url_invalide"
    remote_allowed = (parts.scheme == "https" and host == ALLOWED_HOST and port in (None, 443)
                      and parts.username is None and parts.password is None)
    loopback_allowed = parts.scheme == "http" and host in LOOPBACK
    if not remote_allowed and not loopback_allowed:
        return "ERROR", "transport_refuse" if parts.scheme != "https" else "destination_non_autorisee"
    problem = "source_canonique_requise" if host == ALLOWED_HOST and os.path.realpath(args.desired) != os.path.realpath(DEFAULT_DESIRED) else instance_problem(args.desired, args.instance)
    if problem:
        return "AMBIGUOUS", problem
    token = os.environ.get(args.token_env, "")
    if not token:
        return "ERROR", "jeton_absent"
    providers, error = fetch(args.url, token, "config/providers", {})
    if error:
        return ("ACCESS_DENIED", error) if error == "acces_refuse" else ("ERROR", error)
    item, error = fetch(args.url, token, "music/item_by_uri", {"uri": args.uri})
    if error:
        return ("ACCESS_DENIED", error) if error == "acces_refuse" else ("ERROR", error)
    return classify({"providers": providers, "item": item}, args.instance)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--input", help="document JSON hors ligne (providers + item)")
    parser.add_argument("--url", help="URL de l'API Music Assistant (https, hote autorise)")
    parser.add_argument("--uri", help="URI du titre (jellyfin://track/<id>)")
    parser.add_argument("--desired", default=DEFAULT_DESIRED, help="source Git de l'instance Polyfin attendue")
    parser.add_argument("--instance", required=True, help="instance MA attendue (non secret)")
    parser.add_argument("--token-env", default=TOKEN_ENV, help="variable d'environnement du jeton")
    args = parser.parse_args(argv)
    if bool(args.input) == bool(args.url) or (args.url and not args.uri):
        parser.error("--input, ou --url avec --uri, est requis")
    if not INSTANCE_RE.match(args.instance):
        parser.error("--instance doit etre un identifiant borne (lettres, chiffres, '.', '_', '-')")
    verdict, reason = read(args)
    print(f"MA_POLYFIN_AVAILABILITY={verdict} reason={reason} instance={args.instance}")
    return EXIT[verdict]


if __name__ == "__main__":
    sys.exit(main())
