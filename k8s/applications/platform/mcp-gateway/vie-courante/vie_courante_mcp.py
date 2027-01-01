"""Serveur MCP « vie courante » (PRD-243 à PRD-245) : un calcul en lecture seule, bibliothèque standard seule.

Appelé par la passerelle MCP uniquement (règle réseau). Il ne garde aucun secret, n'écrit rien, ni journal ni fichier, et n'appelle
aucun réseau. /echeances/mcp calcule des dates depuis une fiche donnée par l'assistant.
echeances.py vient du plugin vie-courante d'agent-harness ; un correctif se fait ici d'abord.
"""
import datetime as dt
import json
import os
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # python3 -I ne l'ajoute pas
import echeances  # noqa: E402


class Refus(Exception):
    """Erreur dont le texte peut être montré à l'assistant."""


DATE = {"type": "string", "format": "date"}
TEXTE = {"type": "string", "maxLength": 200}
NOMBRE = {"type": "integer", "minimum": 1}


def objet(props, *requis):
    return {"type": "object", "properties": props, "required": list(requis), "additionalProperties": False}


def liste(item):
    return {"type": "array", "maxItems": 100, "items": item}


FICHES = {
    "sante": objet({
        "naissance": DATE,
        "dernieres": {"type": "object", "description": "Dates connues, par sujet. null = jamais fait ; clé absente = inconnu, une question revient.",
                      "properties": {k: {"type": ["string", "null"], "format": "date"} for k in (
                          "bilan", "dtcap", "pneumocoque", "zona", "vrs", "grippe", "covid", "colorectal", "sein", "col")},
                      "additionalProperties": False},
        "depistages": {**liste({"enum": ["sein", "col"]}), "description": "Seulement si la personne se dit concernée."},
        "col_examen": {"enum": ["hpv", "cytologie"]}, "col_cytologies": NOMBRE,
        "suivis": liste(objet({"titre": TEXTE, "tous_les_mois": NOMBRE, "dit_par": TEXTE, "dernier": DATE}, "titre"))}, "naissance"),
    "voiture": objet({
        "nom": TEXTE, "mise_en_circulation": DATE,
        "controles": liste(objet({"date": DATE, "resultat": {"enum": ["favorable", "majeure", "critique"]},
                                "contre_visite_favorable": {"type": "boolean"}}, "date", "resultat")),
        "assurance_echeance": DATE,
        "revision": objet({"tous_les_mois": NOMBRE, "tous_les_km": NOMBRE, "source": TEXTE, "derniere": DATE,
                         "derniere_km": {"type": "integer", "minimum": 0}}),
        "km": liste(objet({"date": DATE, "km": {"type": "integer", "minimum": 0}}, "date", "km"))}, "nom", "mise_en_circulation"),
    "objet": objet({
        "nom": TEXTE, "achat": DATE, "garantie_mois": NOMBRE, "garantie_source": TEXTE,
        "entretiens": liste(objet({"titre": TEXTE, "tous_les_jours": NOMBRE, "notice": TEXTE, "page": {"type": ["integer", "string"]},
                                 "dernier": DATE, "consommable": TEXTE}, "titre"))}, "nom"),
}
OUTILS = {
    "/echeances/mcp": {
        "name": "calculer_echeances",
        "description": "Dates d'entretien depuis des règles sourcées : santé (bilan, vaccins, dépistages), voiture (contrôle technique, révision, "
                       "assurance), objet (garantie, entretien de la notice). Donner la seule fiche du genre demandé. N'écrit rien. Ensuite : poser "
                       "les questions de `a_completer` (trois au plus) ; dans le projet Vikunja privé « Échéances », comparer la ligne `Repère :` "
                       "entière des tâches ouvertes. Repère absent : createTask avec `tache` telle quelle. Présent et `glissante` false : updateTask "
                       "si la date diffère. Présent et `glissante` true, ou tâche répétée : ne pas toucher la date. Sans page de notice, aucune "
                       "fréquence. Pas un avis médical.",
        "inputSchema": objet({"genre": {"enum": list(FICHES)}, **FICHES,
                            "jour": {**DATE, "description": "Date du calcul, aujourd'hui par défaut."}}, "genre"),
        "annotations": {"readOnlyHint": True, "openWorldHint": False}},
}


def valider(schema, v, ou="arguments"):
    """Sous-ensemble de JSON Schema utilisé ci-dessus. Un champ inconnu est refusé : une faute de frappe ne passe pas en silence."""
    if "enum" in schema:
        if not isinstance(v, str) or v not in schema["enum"]:
            raise Refus(f"{ou} : une valeur parmi {', '.join(schema['enum'])}.")
        return
    genres = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
    vus = {"object": dict, "array": list, "string": str, "integer": int, "boolean": bool, "null": type(None)}
    if not any(isinstance(v, vus[g]) and not (g == "integer" and isinstance(v, bool)) for g in genres):
        raise Refus(f"{ou} : type attendu {' ou '.join(genres)}.")
    if isinstance(v, dict):
        if set(v) - set(schema["properties"]):
            raise Refus(f"{ou} : champ inconnu ; admis : {', '.join(schema['properties'])}.")
        for k in schema.get("required", []):
            if k not in v:
                raise Refus(f"{ou} : `{k}` est obligatoire.")
        for k, x in v.items():
            valider(schema["properties"][k], x, f"{ou}.{k}")
    elif isinstance(v, list):
        if len(v) > schema["maxItems"]:
            raise Refus(f"{ou} : {schema['maxItems']} éléments au plus.")
        for i, x in enumerate(v):
            valider(schema["items"], x, f"{ou}[{i}]")
    elif isinstance(v, str):
        if len(v) > schema.get("maxLength", 200):
            raise Refus(f"{ou} : texte trop long.")
        if schema.get("format") == "date":
            try:
                if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", v) or not 1900 <= dt.date.fromisoformat(v).year <= 2200:
                    raise ValueError
            except ValueError:
                raise Refus(f"{ou} : date AAAA-MM-JJ attendue.") from None
    elif isinstance(v, int) and not isinstance(v, bool) and not schema.get("minimum", 0) <= v <= schema.get("maximum", 10_000_000):
        raise Refus(f"{ou} : nombre hors limites.")


def calculer(args, aujourdhui):
    genre = args["genre"]
    if set(args) - {"genre", "jour", genre} or genre not in args:
        raise Refus(f"Donner la fiche `{genre}`, et elle seule.")
    fiche = args[genre]
    if genre == "sante" and "col" in fiche.get("depistages", []) and fiche.get("dernieres", {}).get("col") and "col_examen" not in fiche:
        raise Refus("sante.col_examen est obligatoire avec une date de dépistage du col : demander « test HPV ou cytologie ? ».")
    return echeances.calculer(genre, args[genre], echeances.jour(args["jour"]) if "jour" in args else aujourdhui)


def rpc(outil, msg, aujourdhui):
    """Une requête JSON-RPC -> réponse, ou None pour une notification."""
    if not isinstance(msg, dict) or not isinstance(msg.get("params") or {}, dict):
        return {"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "requête invalide"}}
    mid, methode, params = msg.get("id"), msg.get("method"), msg.get("params") or {}
    if mid is None:
        return None
    ok = lambda r: {"jsonrpc": "2.0", "id": mid, "result": r}  # noqa: E731
    if methode == "initialize":
        return ok({"protocolVersion": params.get("protocolVersion", "2025-06-18"), "capabilities": {"tools": {}},
                   "serverInfo": {"name": "vie-courante", "version": "1.0.0"}})
    if methode == "ping":
        return ok({})
    if methode == "tools/list":
        return ok({"tools": [outil]})
    if methode != "tools/call":
        return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "méthode inconnue"}}
    try:
        args = params.get("arguments") or {}
        if params.get("name") != outil["name"]:
            raise Refus("Outil inconnu.")
        valider(outil["inputSchema"], args)
        r = calculer(args, aujourdhui)
        return ok({"content": [{"type": "text", "text": json.dumps(r, ensure_ascii=False)}]})
    except Refus as e:
        texte = str(e)
    except Exception:  # le détail peut porter des données de la personne : il ne sort pas
        texte = "Calcul impossible avec ces données."
    return ok({"isError": True, "content": [{"type": "text", "text": texte}]})


class Handler(BaseHTTPRequestHandler):
    timeout = 30

    def log_message(self, *a):
        pass

    def _send(self, code, obj=None):
        corps = b"" if obj is None else json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(corps)))
        self.end_headers()
        self.wfile.write(corps)

    def do_GET(self):
        self._send(200, {"status": "ok"}) if self.path == "/health" else self._send(405)

    def do_POST(self):
        outil = OUTILS.get(self.path)
        if not outil:
            return self._send(404)
        try:
            taille = int(self.headers.get("Content-Length", "0"))
            if not 0 < taille < 65536:
                return self._send(413)
            msg = json.loads(self.rfile.read(taille))
        except ValueError:
            return self._send(400)
        r = rpc(outil, msg, dt.date.today())
        self._send(202) if r is None else self._send(200, r)


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("MCP_PORT", "3000"))), Handler).serve_forever()
