"""PLT-1185 : essai des outils d'Orilue avec un vrai jeton (docs/operations/orilue-mcp.md, etape 4).

Lance dans le pod `orilue-mcp` ; le jeton arrive sur l'entree standard. Ni jeton ni texte de la personne n'est affiche.
  parcours   PERSONNE FICTIVE SEULEMENT, il ecrit : cinq outils, creation, modification, annulation, refus.
  coupure    lit `mon_cap` toutes les 1,2 s jusqu'au refus. Revoquer la delegation pendant ce temps.
  verdict    hors du pod : lit sur l'entree standard les heures de la coupure et REVOQUE, et juge le delai.
"""

import http.client
import json
import sys
import time
from datetime import UTC, datetime

PERIOD = 1.2  # secondes entre deux lectures : l'incertitude de la mesure
LIMIT = 5  # secondes : promesse d'Orilue (ADR-0012)
failures = []


def check(name, passed):
    print(f"{'PASS' if passed else 'FAIL'} {name}", flush=True)
    if not passed:
        failures.append(name)


def rpc(token, method, **params):
    # JSON seul : le serveur est construit avec `json_response=True` et ne rend jamais de flux SSE.
    headers = {"Content-Type": "application/json", "Accept": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    server = http.client.HTTPConnection("127.0.0.1", 8080, timeout=20)  # dans le pod : rien ne sort
    try:
        server.request("POST", "/mcp", body, headers)
        answer = server.getresponse()
        return answer.status, json.load(answer).get("result", {}) if answer.status == 200 else {}
    finally:
        server.close()


def tool(token, name, **arguments):
    """Code HTTP, motif de refus ou None, reponse."""
    status, result = rpc(token, "tools/call", name=name, arguments=arguments)
    answer = result.get("structuredContent") or {}
    return status, answer.get("refused"), answer


def path(token):
    check("sans jeton : 401", rpc("", "tools/list")[0] == 401)
    check("jeton modifie : 401", rpc(token[:-8] + "AAAAAAAA", "tools/list")[0] == 401)
    status, listed = rpc(token, "tools/list")
    tools = {t["name"]: t["annotations"]["readOnlyHint"] for t in listed.get("tools", [])}
    check("cinq outils, deux ecritures", status == 200 and tools == {
        "mon_cap": True, "mesure": True, "detail": True, "modifier": False, "annuler": False})
    if failures:
        return
    status, refused, cap = tool(token, "mon_cap")
    check("mon_cap repond, cap vide", (status, refused, cap.get("elements")) == (200, None, []))
    check("mesure repond", tool(token, "mesure")[:2] == (200, None))
    if failures:
        return  # jamais d'ecriture dans un espace qui n'est pas vide
    first, second = "Essai fictif", "Essai fictif, suite"
    created = tool(token, "modifier", type="element", code="goal", ancien_texte="", nouveau_texte=first, raison="Essai")
    check("modifier cree un objectif", created[:2] == (200, None))
    code, version = (created[2].get("item", {}).get(k, "") for k in ("code", "version_id"))
    item = {"type": "element", "code": code}
    changed = tool(token, "modifier", **item, ancien_texte=first, nouveau_texte=second, raison="Essai", version_attendue=version)
    check("modifier change le texte", changed[:2] == (200, None))
    check("version depassee : refus", tool(
        token, "modifier", **item, ancien_texte=first, nouveau_texte="Autre", raison="Essai", version_attendue=version)[1] == "conflict")
    check("annuler rend le premier texte", tool(
        token, "annuler", **item, ancien_texte=second, nouveau_texte=first, version_id=version,
        version_attendue=changed[2].get("item", {}).get("version_id", ""), raison="Essai")[:2] == (200, None))
    check("detail montre trois versions", len(tool(token, "detail", **item)[2].get("versions", [])) == 3)


def cut(token):
    accepted = None
    for _ in range(75):
        sent = datetime.now(UTC).isoformat()
        status, refused, _ = tool(token, "mon_cap")
        if (status, refused) != (200, None):
            check("la delegation coupe la session : 403", status == 403 and accepted is not None)
            print(f"DERNIER_ACCEPTE={accepted}\nPREMIER_REFUS={datetime.now(UTC).isoformat()}")
            return
        if accepted is None:
            print("PRET : revoquer maintenant", flush=True)
        accepted = sent
        time.sleep(PERIOD)  # nosemgrep: arbitrary-sleep -- sous la limite de 60 appels par minute
    check("aucun refus en 90 secondes", False)


def verdict(lines):
    """La coupure a eu lieu entre l'envoi du dernier appel accepte et la reponse du premier refus."""
    given = dict(line.split("=", 1) for line in lines.splitlines() if "=" in line)
    revoked, accepted, refused = (datetime.fromisoformat(given[k]) for k in ("REVOQUE", "DERNIER_ACCEPTE", "PREMIER_REFUS"))
    least, most = (accepted - revoked).total_seconds(), (refused - revoked).total_seconds()
    print(f"DELAI={most:.3f} s au plus (limite {LIMIT} s + {PERIOD} s de mesure)")
    check("le refus suit la revocation", most >= 0)
    check("coupure dans le delai", least <= LIMIT and most <= LIMIT + PERIOD)


{"parcours": path, "coupure": cut, "verdict": verdict}[sys.argv[1]](sys.stdin.read().strip())
print(("ORILUE_COUPURE=" if sys.argv[1] == "verdict" else "ORILUE_MCP_ESSAI=") + ("FAIL" if failures else "PASS"))
sys.exit(1 if failures else 0)
