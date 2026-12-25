"""Parle MCP a la passerelle comme le portail Cloudflare et verifie la liste d'outils et les gardes."""

import json
import os
import struct
import sys
import urllib.error
import urllib.parse
import urllib.request
import zlib
from pathlib import Path

EXPECTED = {
    "integrationList",
    "integrationSchema",
    "listPosts",
    "getPost",
    "analyticsOverview",
    "analyticsPost",
    "bestTime",
    "recommendations",
    "watchlist",
    "filesSearch",
    "generatePostContent",
    "generateImageTool",
    "integrationSchedulePostTool",
    "brandProfile",
    "brandMemorySearch",
    "campaignCreate",
    "campaignDashboard",
    "runContentPipeline",
    "designerDesign",
}
# Visuel d'exemple accepte par designerDesign (1080x1350, fond uni, titre, sous-titre).
DOC = json.loads((Path(__file__).parent / "designer-doc.json").read_text())
ONLY_NEW = "designerDesign creates a new design only"
failures = []


def call(url, key, method, params=None, session=None, notify=False, extra=None):
    body = {"jsonrpc": "2.0", "method": method}
    if not notify:
        body["id"] = 1
    if params is not None:
        body["params"] = params
    headers = {
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
        "Authorization": f"Bearer {key}",
        "MCP-Protocol-Version": "2025-06-18",
        **(extra or {}),
    }
    if session:
        headers["Mcp-Session-Id"] = session
    req = urllib.request.Request(url, json.dumps(body).encode(), headers)
    try:
        with urllib.request.urlopen(req, timeout=90) as r:
            status, text, sid = (
                r.status,
                r.read().decode(),
                r.headers.get("Mcp-Session-Id"),
            )
    except urllib.error.HTTPError as e:
        status, text, sid = e.code, e.read().decode(), None
    data = None
    for line in [text] + [
        l[5:].strip() for l in text.splitlines() if l.startswith("data:")
    ]:
        try:
            data = json.loads(line)
        except ValueError:
            continue
    return status, data, text, sid


INIT = {
    "protocolVersion": "2025-06-18",
    "capabilities": {},
    "clientInfo": {"name": "banc", "version": "1"},
}


def show(label, status, text):
    print(f"{label}: HTTP {status} {text[:600]!r}")


def direct(url, key):
    status, data, text, sid = call(url, key, "initialize", INIT)
    show("direct initialize", status, text)
    call(url, key, "notifications/initialized", session=sid, notify=True)
    status, data, text, _ = call(url, key, "tools/list", {}, sid)
    tools = ((data or {}).get("result") or {}).get("tools") or []
    print(f"direct tools/list: HTTP {status} octets={len(text)} outils={len(tools)}")
    print("noms:", " ".join(sorted(t["name"] for t in tools)))
    missing = sorted(EXPECTED - {t["name"] for t in tools})
    print("absents:", " ".join(missing) or "aucun")
    if status != 200 or missing:
        failures.append(f"liste directe incomplete: HTTP {status}, manque {missing}")
    for t in tools:
        for k in ("inputSchema", "outputSchema"):
            s = t.get(k)
            if s is not None and (not isinstance(s, dict) or s.get("type") != "object"):
                print(f"schema atypique: {t['name']}.{k}: {json.dumps(s)[:200]}")
    for m in ("prompts/list", "resources/list", "resources/templates/list"):
        status, _, text, _ = call(url, key, m, {}, sid)
        show(f"direct {m}", status, text)


def gateway(url, key):
    status, data, text, _ = call(url, key, "initialize", INIT)
    show("passerelle initialize", status, text)
    status, data, text, _ = call(url, key, "tools/list", {})
    tools = {t["name"] for t in ((data or {}).get("result") or {}).get("tools") or []}
    print(f"passerelle tools/list: HTTP {status} outils={len(tools)} {sorted(tools)}")
    if not tools:
        show("passerelle tools/list", status, text)
    got = {n for n in tools if n.startswith("postmill_")}
    if got != {"postmill_" + n for n in EXPECTED}:
        failures.append(
            f"liste Postmill differente: manque {sorted(EXPECTED - {n[9:] for n in got})}"
        )
    for m, field in (
        ("prompts/list", "prompts"),
        ("resources/list", "resources"),
        ("resources/templates/list", "resourceTemplates"),
    ):
        status, data, text, _ = call(url, key, m, {})
        show(f"passerelle {m}", status, text)
        if field not in ((data or {}).get("result") or {}):
            failures.append(f"{m}: le portail exige une liste, meme vide")


def badkey(url, key):
    status, data, text, _ = call(url, key, "tools/list", {})
    show("cle invalide tools/list", status, text)
    if status != 403 or "Invalid API Key" not in text or (data or {}).get("result"):
        failures.append("cle Postmill invalide: refus 403 attendu, sans aucun outil")


def png_colors(raw):
    """Dimensions et nombre d'octets de pixels distincts d'un PNG non entrelace."""
    if raw[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    width, height = struct.unpack(">II", raw[16:24])
    pos, data = 8, b""
    while pos < len(raw):
        size = struct.unpack(">I", raw[pos : pos + 4])[0]
        if raw[pos + 4 : pos + 8] == b"IDAT":
            data += raw[pos + 8 : pos + 8 + size]
        pos += size + 12
    return width, height, len(set(zlib.decompress(data)))


def compose(url, key):
    """Visuel et campagne par la passerelle, puis les refus de designerDesign (PLT-1075)."""

    def tool(name, args):
        status, data, text, _ = call(
            url, key, "tools/call", {"name": "postmill_" + name, "arguments": args}
        )
        show(f"appel {name} {json.dumps(args)[:110]}", status, text)
        result = (data or {}).get("result") or {}
        value = result.get("structuredContent")
        if value is None:
            try:
                value = json.loads(result["content"][0]["text"])
            except (KeyError, IndexError, ValueError):
                value = {}
        return value if isinstance(value, dict) else {}, text

    made, text = tool("designerDesign", {"name": "banc", "doc": DOC})
    preview, design = made.get("previewUrl"), made.get("designId")
    if not (preview and design):
        failures.append(f"visuel non cree: {text[:300]}")
    else:
        # Adresse publique fictive du banc : lue sur le Postmill du banc.
        path = preview[preview.index("/uploads/") :]
        with urllib.request.urlopen(os.environ["PM_URL"] + path, timeout=30) as r:
            raw = r.read()
        got = png_colors(raw)
        print(f"PNG octets={len(raw)} (largeur, hauteur, octets distincts)={got}")
        if not got or got[:2] != (1080, 1350) or got[2] < 8:
            failures.append(f"PNG illisible ou vide: {got}")
        Path(os.environ.get("PNG_OUT") or os.devnull).write_bytes(raw)

    # Image vectorielle qui cite une adresse du temoin du banc ; run.sh compte les requetes recues. Postmill
    # l'admet et la dessine : son rectangle couvre la page, le PNG egale donc celui d'une page rouge.
    def rendered(background, *children):
        doc = json.loads(json.dumps(DOC))
        doc["outputs"][0].update(background=background, children=list(children))
        made, text = tool("designerDesign", {"doc": doc})
        url_png = made.get("previewUrl")
        if not url_png:
            failures.append(f"image vectorielle: aucun rendu: {text[:300]}")
            return None
        with urllib.request.urlopen(os.environ["PM_URL"] + url_png[url_png.index("/uploads/") :], timeout=30) as r:
            return r.read()

    body = (
        '<rect width="1080" height="1350" fill="#FF0000"/>'
        '<image href="http://temoin:8000/image.png" width="10" height="10"/>'
    )
    whole = f'<svg xmlns="http://www.w3.org/2000/svg" width="1080" height="1350">{body}</svg>'
    box = {"x": 0, "y": 0, "width": 1080, "height": 1350, "rotation": 0, "opacity": 1, "locked": False, "hidden": False}
    red = rendered("#FF0000")
    for element in (
        dict(box, id="icone", type="icon", src=body, viewBox="0 0 1080 1350"),
        dict(box, id="image", type="image", src="data:image/svg+xml," + urllib.parse.quote(whole)),
    ):
        got = rendered("#000000", element)
        same = red is not None and got == red
        print(f"image vectorielle {element['type']}: dessinee={same}")
        if not same:
            failures.append(f"image vectorielle {element['type']}: non dessinee comme attendu")

    # La liste vue par l'agent : avertissement de relance, et un brouillon ne prend aucune campagne.
    _, data, text, _ = call(url, key, "tools/list", {})
    listed = {t["name"]: t for t in ((data or {}).get("result") or {}).get("tools", [])}
    note = listed.get("postmill_runContentPipeline", {}).get("description", "")
    print(f"description runContentPipeline: ...{note[-120:]}")
    if "Ne pas relancer après un délai dépassé" not in note:
        failures.append("runContentPipeline: avertissement de relance absent de la liste")
    draft = listed.get("postmill_integrationSchedulePostTool", {}).get("inputSchema", {})
    fields = sorted(draft.get("properties", {}).get("socialPost", {}).get("items", {}).get("properties", {}))
    print(f"champs d'un brouillon: {fields}")
    if not fields or "campaign" in json.dumps(draft).lower():
        failures.append(f"brouillon: schema inattendu {fields}")

    brand, text = tool("brandProfile", {})
    if "all" not in brand:
        failures.append(f"brandProfile: {text[:300]}")
    campaign, text = tool("campaignCreate", {"name": "banc"})
    if not campaign.get("id"):
        failures.append(f"campaignCreate: {text[:300]}")
    else:
        board, text = tool("campaignDashboard", {"id": campaign["id"]})
        if board.get("id") != campaign["id"]:
            failures.append(f"campaignDashboard: {text[:300]}")
    # Sans modele ni memoire indexee sur le banc, Postmill repond une erreur d'outil connue. Seule cette
    # reponse prouve que l'appel l'a atteint : un delai depasse ou un refus de la passerelle est un echec.
    for name, args, reason in (
        ("runContentPipeline", {"brief": "banc", "platforms": ["linkedin"]}, "rejected the API key (HTTP 401)"),
        ("brandMemorySearch", {"query": "banc"}, "RAG is not enabled for this organization"),
    ):
        _, text = tool(name, args)
        if "TOOL_EXECUTION_FAILED" not in text or reason not in text:
            failures.append(f"{name}: reponse de Postmill non prouvee: {text[:300]}")

    for args in ({"name": "utm", "utmEnabled": True}, {"inputData": {"name": "utm", "utmEnabled": True}}):
        _, text = tool("campaignCreate", args)
        if "does not take utmEnabled" not in text:
            failures.append(f"campaignCreate utm non refuse: {json.dumps(args)[:160]}")

    def remote(key_name):
        doc = json.loads(json.dumps(DOC))
        element = dict(doc["outputs"][0]["children"][0], id="img", type="image")
        element[key_name] = "https://www.gstatic.com/webp/gallery/1.png"
        doc["outputs"][0]["children"].append(element)
        return doc

    background = json.loads(json.dumps(DOC))
    background["outputs"][0]["bg"] = {"type": "image", "src": "//example.com/a.png"}
    op = {"op": "updateElement", "outputIndex": 0, "elementId": "title"}
    hidden = json.dumps(remote("src"))
    refused = [
        {"designId": design or "x"},
        {"designId": design or "x", "doc": DOC},
        {"designId": None, "doc": DOC},
        *({"doc": remote(k)} for k in ("src", "originalSrc", "maskSrc")),
        {"doc": background},
        {"doc": DOC, "ops": [dict(op, patch={"src": "HTTP://example.com/a.png"})]},
        {"doc": DOC, "ops": [dict(op, patch={"src": " https://example.com/a.png"})]},
        {"doc": hidden},
        {"doc": hidden.replace('"src"', '"\\u0073rc"')},
        {"inputData": {"designId": design or "x", "doc": DOC}},
        {"ops": json.dumps([{"op": "setDoc", "doc": remote("src")}])},
    ]
    for args in refused:
        _, text = tool("designerDesign", args)
        if ONLY_NEW not in text:
            failures.append(f"non refuse par la garde: {json.dumps(args)[:160]}")
    # Une image deja dans Postmill, en chemin relatif, reste admise.
    own = remote("src")
    if preview:
        own["outputs"][0]["children"][-1]["src"] = preview[preview.index("/uploads/") :]
        made, text = tool("designerDesign", {"doc": own})
        if not made.get("designId"):
            failures.append(f"image /uploads/ refusee: {text[:300]}")
    # Une image de la mediatheque sert de fond par son fileId, sans adresse.
    if made.get("previewFileId"):
        library = json.loads(json.dumps(DOC))
        library["outputs"][0]["bg"] = {"type": "image", "fileId": made["previewFileId"]}
        framed, text = tool("designerDesign", {"doc": library})
        if not framed.get("designId"):
            failures.append(f"fond par fileId refuse: {text[:300]}")
    # Publier, approuver, supprimer, et ce qui reste ferme.
    for name, args in (
        ("campaignTag", {"campaignId": campaign.get("id") or "x", "action": "tag", "entityType": "post", "entityId": "x"}),
        ("approveDraft", {"postId": "x"}),
        ("deletePost", {"postId": "x"}),
        ("reschedulePost", {"postId": "x"}),
        ("campaignUpdate", {"id": "x", "archived": True}),
        ("stockSearch", {"query": "x", "kind": "photos"}),
        ("uploadFromUrlTool", {"url": "https://www.gstatic.com/webp/gallery/1.png"}),
    ):
        _, text = tool(name, args)
        if "unknown resource" not in text.lower():
            failures.append(f"{name} non refuse par la passerelle")
    _, text = tool(
        "integrationSchedulePostTool",
        {"socialPost": [{"type": "now"}]},
    )
    if "only drafts are admitted" not in text:
        failures.append("publication non refusee")


def guards(url, key):
    def tool(name, args):
        status, _, text, _ = call(
            url, key, "tools/call", {"name": "postmill_" + name, "arguments": args}
        )
        show(f"appel {name} {json.dumps(args)[:110]}", status, text)
        return text

    post = {
        "integrationId": "inexistant",
        "isPremium": False,
        "date": "2030-01-01T10:00:00Z",
        "shortLink": False,
        "postsAndComments": [{"content": "banc", "attachments": []}],
        "settings": [],
    }
    draft = "only drafts are admitted"
    for kind in ("now", "schedule", "Draft", None):
        p = dict(post) if kind is None else dict(post, type=kind)
        if draft not in tool("integrationSchedulePostTool", {"socialPost": [p]}):
            failures.append(f"publication type={kind} non refusee par la passerelle")
    if draft not in tool(
        "integrationSchedulePostTool",
        {"socialPost": [dict(post, type="draft"), dict(post, type="now")]},
    ):
        failures.append("melange brouillon et publication non refuse")
    if draft in tool(
        "integrationSchedulePostTool", {"socialPost": [dict(post, type="draft")]}
    ):
        failures.append("brouillon refuse par la passerelle")
    # Hors de la liste, meme avec une adresse publique valide : refus de la passerelle, pas de Postmill.
    if "unknown resource" not in tool(
        "uploadFromUrlTool", {"url": "https://www.gstatic.com/webp/gallery/1.png"}
    ):
        failures.append("import par adresse non refuse par la passerelle")
    if "deleted" in tool("deletePost", {"postId": "inexistant"}).lower():
        failures.append("suppression non refusee")
    tool("integrationList", {})
    tool("filesSearch", {})


if __name__ == "__main__":
    mode, url = sys.argv[1:3]
    key = os.environ["BENCH_KEY"]
    modes = {"direct": direct, "gateway": gateway, "guards": guards, "badkey": badkey, "compose": compose}
    modes[mode](url, key)
    for f in failures:
        print("FAIL", f)
    print(f"BANC_{mode.upper()}={'FAIL' if failures else 'PASS'}")
    sys.exit(bool(failures))
