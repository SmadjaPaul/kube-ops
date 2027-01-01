"""Serveur d'essai des cartes de choix (PLT-1190) : questions, réponses et refus, sans réseau. PASS = contrat respecté."""
import importlib.util, json, sys, threading, urllib.error, urllib.request
from http.server import ThreadingHTTPServer

spec = importlib.util.spec_from_file_location("e", "k8s/applications/platform/mcp-gateway/essai-cartes/essai_cartes_mcp.py")
e = importlib.util.module_from_spec(spec); spec.loader.exec_module(e)
TOKEN = "jeton-fictif-" + "x" * 32
srv = ThreadingHTTPServer(("127.0.0.1", 0), e.handler(TOKEN)); threading.Thread(target=srv.serve_forever, daemon=True).start()
fails = []


def check(ok, msg):
    if not ok: fails.append(msg)


def post(method, params=None, token=TOKEN, raw=None, **msg):
    body = raw or json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}, **msg}).encode()
    r = urllib.request.Request(f"http://127.0.0.1:{srv.server_port}/mcp", body, {"Authorization": f"Bearer {token}"})
    try:
        with urllib.request.urlopen(r, timeout=5) as x: return x.status, json.loads(x.read() or b"null")
    except urllib.error.HTTPError as x: return x.code, json.loads(x.read() or b"null")


def meta(caps, version=e.VERSION):
    return {e.META + "protocolVersion": version, e.META + "clientCapabilities": caps}


def call(caps={"elicitation": {"form": {}}}, subject="Dentiste", **more):
    return post("tools/call", {"name": "proposer_creneau", "arguments": {"sujet": subject}, "_meta": meta(caps), **more})[1]


def answer(state, **a):
    return call(requestState=state, inputResponses={"creneau": a})


check(post("ping", token="mauvais")[0] == 401, "jeton refusé")
check(post("", raw=b"[1]")[0] == 400, "lot refusé")
check(post("notifications/initialized", id=None)[0] == 202, "notification 202")
d = post("server/discover", {"_meta": meta({})})[1]["result"]
check(d["supportedVersions"] == [e.VERSION] and d["resultType"] == "complete", "découverte")
check(post("tools/list", {"_meta": meta({}, "2099-01-01")})[1]["error"]["code"] == -32022, "version inconnue")
i = post("initialize", {"protocolVersion": "2025-06-18"})[1]["result"]
check(i["protocolVersion"] == "2025-06-18" and "resultType" not in i, "ancien client")
check([t["name"] for t in post("tools/list")[1]["result"]["tools"]] == ["proposer_creneau"], "un seul outil")

q = call()["result"]
form = q["inputRequests"]["creneau"]["params"]
check(q["resultType"] == "input_required" and form["mode"] == "form" and "Dentiste" in form["message"], "question posée")
check([o["const"] for o in form["requestedSchema"]["properties"]["creneau"]["oneOf"]] == [*e.SLOTS, "aucun"], "quatre choix")
state = q["requestState"]
r = answer(state, action="accept", content={"creneau": "mardi-10h"})["result"]
check(r["resultType"] == "complete" and r["structuredContent"] == {"choix": "mardi-10h"}, "choix rendu")
check(answer(state, action="accept", content={"creneau": "aucun"})["result"]["structuredContent"] == {"choix": "aucun"}, "aucun")
for action in ("decline", "cancel"):
    r = answer(state, action=action)["result"]
    check(r["structuredContent"] == {"choix": None} and not r.get("isError"), action)
for bad in ({"creneau": "lundi"}, {"creneau": ["mardi-10h"]}, {}, None):
    check("error" in answer(state, action="accept", content=bad), f"réponse refusée : {bad}")
ok = {"action": "accept", "content": {"creneau": "mardi-10h"}}
for bad in (None, "", "a.b", state[:-1] + ("0" if state[-1] != "0" else "1")):
    check("error" in answer(bad, **ok), f"état refusé : {bad}")
check("error" in call(subject="Autre", requestState=state, inputResponses={"creneau": ok}), "état d'un autre appel")
key = b"k"
late = {"name": "proposer_creneau", "arguments": {}, "_meta": meta({}), "requestState": e.seal(key, "Rendez-vous d'essai", 0),
        "inputResponses": {"creneau": ok}}
check("result" in e.rpc(key, {"id": 1, "method": "tools/call", "params": late}, now=60)[1], "état valide à 60 s")
check("error" in e.rpc(key, {"id": 1, "method": "tools/call", "params": late}, now=e.STATE_SECONDS + 1)[1], "état expiré")
check("resultType" in call({"elicitation": {}})["result"] and "inputRequests" in call({"elicitation": {}})["result"], "elicitation {} = formulaire")
for caps in ({}, {"elicitation": {"url": {}}}):
    check("Mardi à 10 h" in call(caps)["result"]["content"][0]["text"], "repli en texte")
old = post("tools/call", {"name": "proposer_creneau", "arguments": {}})[1]["result"]
check("Mardi à 10 h" in old["content"][0]["text"] and "resultType" not in old, "repli ancien client")
check("error" in post("tools/call", {"name": "autre"})[1], "outil inconnu")
print("ESSAI_CARTES_MCP=" + ("FAIL " + "; ".join(fails) if fails else "PASS"))
sys.exit(bool(fails))
