"""Parle MCP a la passerelle comme le portail Cloudflare et verifie la liste d'outils et les gardes."""

import json
import os
import sys
import urllib.error
import urllib.request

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
    "uploadFromUrlTool",
    "integrationSchedulePostTool",
}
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
    refuse = "give a public https url"
    for u in (
        "https://auth.smadja.dev/x.png",
        "https://10.0.20.192/x.png",
        "http://example.com/x.png",
        "https://user@auth.smadja.dev/x.png",
    ):
        if refuse not in tool("uploadFromUrlTool", {"url": u}):
            failures.append(f"adresse {u} non refusee")
    if refuse in tool(
        "uploadFromUrlTool", {"url": "https://www.gstatic.com/webp/gallery/1.png"}
    ):
        failures.append("adresse publique refusee")
    if "deleted" in tool("deletePost", {"postId": "inexistant"}).lower():
        failures.append("suppression non refusee")
    tool("integrationList", {})
    tool("filesSearch", {})


if __name__ == "__main__":
    mode, url = sys.argv[1:3]
    key = os.environ["BENCH_KEY"]
    {"direct": direct, "gateway": gateway, "guards": guards, "badkey": badkey}[mode](
        url, key
    )
    for f in failures:
        print("FAIL", f)
    print(f"BANC_{mode.upper()}={'FAIL' if failures else 'PASS'}")
    sys.exit(bool(failures))
