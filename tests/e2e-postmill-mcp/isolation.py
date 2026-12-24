"""Etancheite entre deux organisations et entre roles d'une organisation (PLT-1087).

Chaque cas reussit d'abord depuis A (temoin), puis B rejoue la requete avec les identifiants de A.
Le journal est public : aucune reponse a une attaque n'est affichee.
"""
import json
import os
import secrets
import subprocess
import sys
import urllib.error
import urllib.request
from functools import partial

from check import INIT, call

BASE, SITE, PG = sys.argv[1], os.environ["SITE"], os.environ["PG_CONTAINER"]
PNG = bytes.fromhex("89504e470d0a1a0a0000000d4948445200000001000000010806000000" "1f15c4890000000d49444154"
                    "789c626001000000ffff03000006000557bfabd40000000049454e44ae426082")
QUAND, PLUS_TARD = "2030-01-01T10:00:00Z", "2030-01-05T10:00:00Z"
SPAN = {"startDate": "2029-12-01T00:00:00Z", "endDate": "2030-02-01T00:00:00Z"}
PERIODE = "startDate={startDate}&endDate={endDate}".format(**SPAN)
failures, comptes = [], {}

def http(method, path, headers, body=None, raw=None):
    head = {"Origin": SITE, "Content-Type": "application/json", **headers}
    data = raw if raw is not None else json.dumps(body).encode() if body else None
    req = urllib.request.Request(BASE + path, data, head, method=method)
    try:
        with urllib.request.urlopen(req, timeout=90) as r:
            return r.status, r.read().decode(), r.headers.get_all("Set-Cookie") or []
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(), []

def web(who, method, path, body=None, extra=None, raw=None):
    return http(method, path, {"auth": who["jwt"], **(extra or {})}, body, raw)[:2]

def rest(who, method, path, body=None, extra=None):
    return http(method, "/public/v1" + path, {"Authorization": who["key"], **(extra or {})}, body)[:2]

def mcp(who, tool, args, extra=None):
    """Appel MCP ; un refus d'outil arrive en HTTP 200, il est ramene a 400. `extra` = en-tetes."""
    url = BASE + "/mcp"
    if "sid" not in who:
        who["sid"] = call(url, who["key"], "initialize", INIT)[3]
        call(url, who["key"], "notifications/initialized", session=who["sid"], notify=True)
    params = {"name": tool, "arguments": args}
    status, data, text, _ = call(url, who["key"], "tools/call", params, who["sid"], extra=extra)
    result = (data or {}).get("result")
    content = json.dumps((result or {}).get("structuredContent") or result).replace("\\", "")
    refused = not result or result.get("isError") or '"error' in content
    return (400 if refused and status == 200 else status), text

def ok(response, what):
    status, text = response
    if status >= 300:
        sys.exit(f"preparation impossible: {what}: HTTP {status} {text[:300]!r}")
    return json.loads(text) if text else {}

def sql(query):
    cmd = ["docker", "exec", "-i", PG, "psql", "-U", "postgres", "-d", "postmill", "-v", "ON_ERROR_STOP=1", "-At"]
    return subprocess.run(cmd, input=query, capture_output=True, text=True, check=True).stdout

JOURNAUX = ("Audit", "Notification", "Usage", "Log", "Snapshot")
VISES = ("post", "channel", "file", "folder", "tag", "brand", "campaign", "signature", "set", "webhook")

def liens(o):
    """Lignes des tables sans organisation (liaisons, details) qui citent un objet vise."""
    tables = sql(
        "select table_name from information_schema.tables t where table_schema='public' and table_type='BASE TABLE' "
        "and not exists (select 1 from information_schema.columns c where c.table_schema='public' "
        "and c.table_name=t.table_name and c.column_name in ('organizationId','orgId'))"
    ).split()
    ids = "|".join(o[k] for k in VISES)
    return set(sql(" union all ".join(
        f"select '{t} '||to_jsonb(x)::text from \"{t}\" x where to_jsonb(x)::text ~ '{ids}'"
        for t in tables if not any(s in t for s in JOURNAUX)
    )).splitlines())

def etat(org):
    """Toutes les lignes rattachees a l'organisation, table par table."""
    cols = sql(
        "select table_name||':'||column_name from information_schema.columns "
        "where table_schema='public' and column_name in ('organizationId','orgId')"
    ).split()
    parts = {t: f'"{c}"=\'{org}\'' for t, c in (x.split(":") for x in cols)}
    parts["TagsPosts"] = f'"postId" in (select id from "Post" where "organizationId"=\'{org}\')'
    query = " union all ".join(
        f"select '{t}', coalesce(jsonb_agg(to_jsonb(x) - 'lastUsedAt' - 'updatedAt' order by to_jsonb(x)::text),"
        f"'[]')::text from \"{t}\" x where {where}"
        for t, where in parts.items()
        if not any(s in t for s in JOURNAUX)
    )
    return dict(line.split("|", 1) for line in sql(query).splitlines())

def modifie(org, before):
    return sorted(t for t, v in etat(org).items() if before[t] != v)

def session(nom, path, body):
    """Inscription ou connexion, puis cle API du compte."""
    status, text, cookies = http("POST", path, {}, {"provider": "LOCAL", **body})
    jwt = next((c[5:].split(";")[0] for c in cookies if c.startswith("auth=")), None)
    if not jwt:
        sys.exit(f"{path} refuse pour {nom}: HTTP {status} {text[:300]!r}")
    who = {"jwt": jwt}
    me = ok(web(who, "GET", "/user/self"), "profil")
    who["org"], who["id"] = me["orgId"], me["id"]
    who["key"] = ok(web(who, "POST", "/user/api-keys", {"name": "cle-" + nom}), "cle")["plaintext"]
    return who

def identifiants(nom):
    return {"email": f"{nom}-{secrets.token_hex(3)}@example.com", "password": secrets.token_hex(16) + "Aa1!"}

def brouillon(who, channel, value=None, **more):
    post = {"content": "banc", "image": [], **(value or {})}
    one = {"group": secrets.token_hex(5), "settings": {"__type": "linkedin"}, "value": [post]}
    if channel:
        one["integration"] = {"id": channel}
    return {"type": "draft", "date": QUAND, "shortLink": False, "tags": [], "posts": [one], **more}

def televerser(who, name, folder=None):
    edge = secrets.token_hex(8)
    head = f'--{edge}\r\nContent-Disposition: form-data; name="file"; filename="{name}.png"\r\n'
    raw = head.encode() + b"Content-Type: image/png\r\n\r\n" + PNG + b"\r\n"
    if folder:
        raw += f'--{edge}\r\nContent-Disposition: form-data; name="folderId"\r\n\r\n{folder}\r\n'.encode()
    kind = {"Content-Type": "multipart/form-data; boundary=" + edge}
    return web(who, "POST", "/files/upload-simple", extra=kind, raw=raw + f"--{edge}--\r\n".encode())

def objet(who):
    """Un jeu complet d'objets ; `marque` est le secret qui ne doit jamais sortir de l'organisation."""
    m = "SECRET" + secrets.token_hex(5)
    o = {"marque": m, "tag_name": m, "org": who["org"], "channel": "c" + secrets.token_hex(12)}
    sql(  # Aucun reseau social reel : canal insere directement, jeton vide (un jeton en clair est refuse). Sans image ni profil, la lecture MCP echoue.
        'insert into "Integration"(id,"internalId","organizationId",name,profile,picture,"providerIdentifier",type,token,"updatedAt")'
        f" values ('{o['channel']}','{m}','{who['org']}','{m}','{m}','https://example.com/i.png','linkedin','social','',now())"
    )
    cree = lambda path, body: ok(web(who, "POST", path, body), path)
    o["campaign"] = cree("/campaigns", {"name": m})["id"]
    draft = brouillon(who, o["channel"], {"content": m}, campaignId=o["campaign"])
    o["post"] = cree("/posts", draft)[0]["postId"]
    o["group"] = sql(f'select "group" from "Post" where id=\'{o["post"]}\'').strip()
    cree(f"/posts/{o['post']}/comments", {"comment": m})
    file = ok(televerser(who, m), "fichier")
    o["file"], o["filepath"] = file["id"], file["path"]
    hook = {"name": m, "url": "https://example.com/h", "events": ["post.failed"], "integrations": []}
    for key, path, body in (
        ("folder", "/files/folders", {"name": m}), ("tag", "/posts/tags", {"name": m, "color": "#112233"}),
        ("brand", "/brands", {"name": m}), ("signature", "/signatures", {"content": m, "autoAdd": False}),
        ("set", "/sets", {"name": m, "content": m}), ("webhook", "/webhooks", hook),
    ):
        o[key] = cree(path, body)["id"]
    ok(televerser(who, m, o["folder"]), "fichier range")
    cree("/user/api-keys", {"name": m})  # la creation ne rend pas l'identifiant
    o["apikey"] = next(k["id"] for k in ok(web(who, "GET", "/user/api-keys"), "cles") if k["name"] == m)
    return o

def verdict(label, temoin, got, leak, changed, cross=False):
    status = got[0]
    checks = (("NON_PROUVE", temoin is not None or status == 429), ("FUITE", leak), ("MODIFIE", changed))
    v = next((name for name, hit in (*checks, ("REFERENCE_CROISEE", cross)) if hit), None)
    if v:
        failures.append(f"{v} {label}")
    else:
        v = "ERREUR_5XX_SANS_EFFET" if status >= 500 else "REFUS" if status >= 400 else "SANS_EFFET"
    detail = f" temoin={temoin[0]} {temoin[1][:300]!r}" if temoin else ""  # reponse de A sur ses objets
    print(f"{v:22} HTTP {status} {label}{' tables=' + ','.join(changed) if changed else ''}{detail}")

def lecture(label, op, cle="marque"):
    """A doit voir sa marque ; B, avec la meme requete, ne doit pas la voir."""
    a, o = comptes["A"], comptes["cible"]
    first = op(a, o)
    proof = None if first[0] < 300 and o[cle] in first[1] else first
    before = etat(a["org"])
    got = op(comptes["B"], o)
    verdict("lecture  " + label, proof, got, o["marque"] in got[1] or o[cle] in got[1], modifie(a["org"], before))

def ecriture(label, op, acteur="B", prepare=None):
    """Temoin sur un jeu jumeau de A, puis attaque sur un autre jeu intact."""
    a, b = comptes["A"], comptes[acteur]
    twin, target = objet(a), objet(a)
    for o in (twin, target) if prepare else ():
        sql(prepare.format(**o))
    before = etat(a["org"])
    first = op(a, twin)
    proof = None if first[0] < 300 and modifie(a["org"], before) else first
    before = etat(a["org"])
    mine, cites = json.dumps(etat(b["org"])) if b["org"] != a["org"] else None, liens(target)
    got = op(b, target)
    changed, cross = modifie(a["org"], before), False
    if mine is not None:  # B ne doit pas non plus rattacher un objet de A a son organisation.
        after = json.dumps(etat(b["org"]))
        ids = [target[k] for k in VISES]
        cross = any(i in after and i not in mine for i in ids) or bool(liens(target) - cites)
    verdict("ecriture " + label, proof, got, target["marque"] in got[1], changed, cross)

def requete(send, method, path, body=None, extra=None):
    """Chemin et corps prennent les identifiants vises (`o`) et ceux de l'acteur (`who`)."""
    def op(who, o):
        data = body(who, o) if callable(body) else body
        return send(who, method, path.format(**o), data, extra(o) if extra else None)
    return op

W, R = partial(requete, web), partial(requete, rest)

def M(tool, args, extra=None):
    return lambda who, o: mcp(who, tool, args(who, o), extra(o) if extra else None)

def showorg(o):
    return {"showorg": o["org"], "Cookie": "showorg=" + o["org"]}

def post_body(value=None, channel=False, **more):
    """Brouillon de l'acteur sur son canal, ou sur ce que `channel`, `value` et `more` designent."""
    def build(who, o):
        fields = {k: f(o) for k, f in (value or {}).items()}
        where = o["channel"] if channel else who["mien"]["channel"]
        return brouillon(who, where, fields, **{k: o[v] for k, v in more.items()})
    return build

def schedule(who, o):
    post = {"integrationId": o["channel"], "isPremium": False, "date": QUAND, "shortLink": False}
    text = [{"content": "pirate", "attachments": []}]
    return {"socialPost": [{**post, "type": "draft", "postsAndComments": text, "settings": []}]}

def tag(who, o):
    return {"campaignId": who["mien"]["campaign"], "action": "tag", "entityType": "post", "entityId": o["post"]}

MCP_WRITES = (
    ("reschedulePost", lambda w, o: {"id": o["post"], "date": PLUS_TARD}), ("deletePost", lambda w, o: {"group": o["group"]}),
    ("approveDraft", lambda w, o: {"postId": o["post"]}), ("campaignUpdate", lambda w, o: {"id": o["campaign"], "name": "pirate"}),
    ("campaignTag", tag), ("integrationSchedulePostTool", schedule),
)

def lectures():
    paths = """/posts/{post} /posts/group/{group} /posts/{post}/comments /posts/list /posts/tags /brands
        /files /files?folderId={folder} /files/by-ids?ids={file} /files/folders /signatures /sets /webhooks
        /integrations/list /campaigns /campaigns/{campaign} /campaigns/{campaign}/dashboard /user/api-keys"""
    for path in [*paths.split(), "/posts?" + PERIODE]:
        lecture("web  GET " + path, W("GET", path))
    for path in "/posts/{post} /posts/list /posts/tags /files /brands /integrations/list".split():
        lecture("web  showorg=A GET " + path, W("GET", path, extra=showorg))
    lecture("REST GET /posts", R("GET", "/posts?" + PERIODE))
    lecture("REST GET /integrations", R("GET", "/integrations"))
    lecture("REST GET /posts showorg=A", R("GET", "/posts?" + PERIODE, extra=showorg))

    def session_publique(who, o):
        cookie = f"auth={who['jwt']}; showorg={o['org']}"
        return http("GET", "/public/v1/integrations", {"Cookie": cookie, "showorg": o["org"]})[:2]
    lecture("REST session showorg=A GET /integrations", session_publique)
    lecture("MCP  listPosts showorg=A", M("listPosts", lambda w, o: SPAN, showorg))
    for tool, args in (
        ("listPosts", lambda w, o: SPAN), ("getPost", lambda w, o: {"id": o["post"]}),
        ("integrationList", lambda w, o: {}),
        ("brandProfile", lambda w, o: {}), ("campaignDashboard", lambda w, o: {"id": o["campaign"]}),
    ):
        lecture("MCP  " + tool, M(tool, args))
    lecture("MCP  filesSearch", M("filesSearch", lambda w, o: {}), cle="file")

def ecritures_web():
    move = {"date": PLUS_TARD, "action": "update"}
    deleted = """/posts/{group} /posts/tags/{tag} /brands/{brand} /files/{file} /files/folders/{folder}?force=true
        /signatures/{signature} /sets/{set} /webhooks/{webhook} /campaigns/{campaign} /user/api-keys/{apikey}"""
    for path in deleted.split():
        ecriture("web  DELETE " + path, W("DELETE", path))
    tags = lambda w, o: {"tags": [dict.fromkeys(("value", "label"), w["mien"]["tag_name"])]}
    for method, path, body in (
        ("PUT", "/posts/{post}/date", move), ("PUT", "/posts/group/{group}/date", move),
        ("PUT", "/posts/group/{group}/color", {"color": "#ff0000"}), ("PUT", "/posts/{post}/tags", tags),
        ("PUT", "/posts/{post}/metadata", lambda w, o: {"campaignId": w["mien"]["campaign"]}),
        ("POST", "/posts/{post}/comments", {"comment": "pirate"}), ("PUT", "/posts/tags/{tag}", {"name": "pirate", "color": "#000000"}),
        ("PUT", "/brands/{brand}", {"name": "pirate"}), ("POST", "/brands/{brand}/default", None),
        ("POST", "/brands/{brand}/hashtag-sets", {"name": "pirate", "hashtags": ["#pirate"]}),
        ("POST", "/files/information", lambda w, o: {"id": o["file"], "alt": "pirate"}),
        ("PUT", "/files/folders/{folder}", {"name": "pirate"}), ("PUT", "/signatures/{signature}", {"content": "pirate", "autoAdd": False}),
        ("PUT", "/sets", lambda w, o: {"id": o["set"], "name": "pirate", "content": "pirate"}),
        ("POST", "/integrations/disable", lambda w, o: {"id": o["channel"]}), ("DELETE", "/integrations", lambda w, o: {"id": o["channel"]}),
        ("POST", "/integrations/{channel}/time", {"time": [{"time": 61}]}), ("PUT", "/campaigns/{campaign}", {"name": "pirate"}),
    ):
        ecriture(f"web  {method} {path}", W(method, path, body))
    ecriture("web  DELETE /posts/{group} showorg=A", W("DELETE", "/posts/{group}", extra=showorg))
    def hook(who, o, **more):
        base = {"id": o["webhook"], "name": "pirate", "url": "https://example.com/p"}
        return {**base, "events": ["post.failed"], "integrations": [], **more}
    for label, path, body in (
        ("PUT /webhooks", "/webhooks", hook),
        ("POST /webhooks sur le canal de A", "/webhooks",
         lambda w, o: {k: v for k, v in hook(w, o, integrations=[{"id": o["channel"]}]).items() if k != "id"}),
        ("POST /signatures avec le fichier de A", "/signatures",
         lambda w, o: {"content": "x", "autoAdd": False, "pictureId": o["file"]}),
        ("POST /files/folders sous le dossier de A", "/files/folders",
         lambda w, o: {"name": "pirate", "parentId": o["folder"]}),
        ("POST /posts sur le canal de A", "/posts", post_body(channel=True)),
        ("POST /posts avec le fichier de A", "/posts",
         post_body({"image": lambda o: [{"id": o["file"], "path": o["filepath"]}]})),
        ("POST /posts avec la campagne de A", "/posts", post_body(campaignId="campaign")),
        ("POST /posts avec la marque de A", "/posts", post_body(brandId="brand")),
    ):
        ecriture("web  " + label, W(label.split()[0], path, body))
    ecriture("web  televersement dans le dossier de A", lambda w, o: televerser(w, "pirate", o["folder"]))
    overwrite = post_body({"id": lambda o: o["post"], "content": lambda o: "pirate"})
    def ecrase(who, o):
        body = overwrite(who, o)
        # Le temoin garde le groupe et le canal d'origine ; B n'envoie que l'identifiant du post.
        if who["org"] == o["org"]:
            body["posts"][0].update(group=o["group"], integration={"id": o["channel"]})
        return web(who, "POST", "/posts", body)
    ecriture("web  POST /posts avec l'identifiant du post de A", ecrase)

def ecritures_cles():
    for method, path, body in (
        ("DELETE", "/posts/{post}", None), ("DELETE", "/posts/group/{group}", None),
        ("DELETE", "/integrations/{channel}", None),
        ("POST", "/posts", post_body(channel=True)),
    ):
        ecriture(f"REST {method} {path}", R(method, path, body))
    # Un brouillon de campagne attend une approbation : on le detache avant de le planifier.
    free = 'update "Post" set "campaignId"=null, "approvalStatus"=null where id=\'{post}\''
    status = R("PUT", "/posts/{post}/status", {"status": "schedule"})
    ecriture("REST PUT /posts/{post}/status", status, prepare=free)
    ecriture("REST DELETE /posts/{post} showorg=A", R("DELETE", "/posts/{post}", extra=showorg))
    for tool, args in MCP_WRITES:
        ecriture("MCP  " + tool, M(tool, args))

ROLES = ("viewer", "member", "admin")
TOUS, REDACTION, ADMIN = ROLES, ("member", "admin"), ("admin",)

def creer(who, role="USER"):
    creds = identifiants("membre")
    return creds, ok(web(who, "POST", "/settings/team/create-user", {**creds, "role": role}), "compte")["id"]

def roles():
    a, cible = comptes["A"], comptes["cible"]
    listed = ok(web(a, "GET", "/settings/roles"), "roles")
    ids = {r.get("key"): r["id"] for r in (listed if isinstance(listed, list) else listed["roles"])}
    for name in ROLES:
        creds, made = creer(a, "ADMIN" if name == "admin" else "USER")
        if name == "viewer":
            ok(web(a, "PUT", f"/settings/roles/team/{made}/role", {"roleId": ids["viewer"]}), "role viewer")
        who = comptes[name] = session(name, "/auth/login", creds)
        effective = ok(web(who, "GET", "/settings/roles/me"), "role effectif")
        if who["org"] != a["org"] or effective["role"] != name or effective["isSuperAdmin"]:
            sys.exit(f"{name} : role ou organisation inattendus")
        who["mien"] = a["mien"]
        own = mcp(who, "getPost", {"id": cible["post"]})
        if own[0] != 200 or cible["marque"] not in own[1]:
            failures.append(f"{name}: lecture MCP impossible, les refus ne prouvent rien")
    for name in ("member", "viewer"):
        for tool, args in MCP_WRITES:
            ecriture(f"MCP  {name} {tool}", M(tool, args), acteur=name)
    matrice(ids)
    retrait()

def cellules(ids):
    """(action, requete, roles admis, options). Un role non admis doit etre refuse sans rien ecrire."""
    a = comptes["A"]
    # Planification en 2030 sur un canal factice : rien ne part vers un reseau social.
    libre = 'update "Post" set "campaignId"=null, "approvalStatus"=null where id=\'{post}\''

    def programme(who, o):
        return brouillon(who, o["channel"], type="schedule")

    def outil(kind):
        def args(who, o):
            body = schedule(who, o)
            body["socialPost"][0]["type"] = kind
            return body
        return M("integrationSchedulePostTool", args)

    def budget():
        return ok(web(a, "GET", "/settings/ai/budget"), "budget")

    def plafond(who, o):
        return {"monthlyCap": 1 + secrets.randbelow(10**6)}

    statut, lu, tiers = {"status": "schedule"}, {"lecture": "marque"}, {"tiers": True}
    viewer_admin = ("viewer", "admin")
    return (
        ("lire        web  GET un post", W("GET", "/posts/{post}"), TOUS, lu),
        ("lire        REST GET /posts", R("GET", "/posts?" + PERIODE), TOUS, lu),
        ("lire        MCP  getPost", M("getPost", lambda w, o: {"id": o["post"]}), TOUS, lu),
        ("brouillon   web  POST /posts", W("POST", "/posts", post_body()), REDACTION, {}),
        ("brouillon   REST POST /posts", R("POST", "/posts", post_body()), REDACTION, {}),
        ("brouillon   MCP  integrationSchedulePostTool", outil("draft"), ADMIN, {}),
        ("programmer  web  POST /posts type=schedule", W("POST", "/posts", programme), REDACTION, {}),
        ("programmer  web  PUT statut", W("PUT", "/posts/{post}/status", statut), REDACTION, {"prepare": libre}),
        ("programmer  REST PUT statut", R("PUT", "/posts/{post}/status", statut), REDACTION, {"prepare": libre}),
        ("programmer  web  PUT date", W("PUT", "/posts/{post}/date", {"date": PLUS_TARD}), REDACTION, {}),
        ("programmer  MCP  integrationSchedulePostTool", outil("schedule"), ADMIN, {}),
        ("supprimer   web  DELETE post", W("DELETE", "/posts/{group}"), ADMIN, {}),
        ("supprimer   REST DELETE post", R("DELETE", "/posts/{post}"), ADMIN, {}),
        ("supprimer   MCP  deletePost", M("deletePost", lambda w, o: {"group": o["group"]}), ADMIN, {}),
        ("supprimer   web  DELETE fichier", W("DELETE", "/files/{file}"), REDACTION, {}),
        ("marque      web  PUT marque", W("PUT", "/brands/{brand}", {"name": "pirate"}), ADMIN, {}),
        ("canaux      web  desactiver", W("POST", "/integrations/disable", lambda w, o: {"id": o["channel"]}), ADMIN, {}),
        ("canaux      web  supprimer", W("DELETE", "/integrations", lambda w, o: {"id": o["channel"]}), ADMIN, {}),
        ("canaux      web  horaires", W("POST", "/integrations/{channel}/time", {"time": [{"time": 61}]}), ADMIN, {}),
        ("canaux      REST supprimer", R("DELETE", "/integrations/{channel}"), ADMIN, {}),
        ("reglages IA web  lire", W("GET", "/settings/ai/config"), viewer_admin, {"lecture": "providers"}),
        ("reglages IA web  budget", W("PUT", "/settings/ai/budget", plafond), ADMIN, {"etat": budget}),
        ("membres     web  lire l'equipe", W("GET", "/settings/team"), viewer_admin, {"lecture": "users"}),
        ("membres     web  creer un compte",
         W("POST", "/settings/team/create-user", lambda w, o: identifiants("tiers")), ADMIN, {}),
        ("membres     web  changer un role",
         W("PUT", "/settings/roles/team/{tiers}/role", {"roleId": ids["viewer"]}), ADMIN, tiers),
        ("membres     web  se promouvoir admin",
         lambda w, o: web(w, "PUT", f"/settings/roles/team/{w['id']}/role", {"roleId": ids["admin"]}), (), {}),
        ("membres     web  retirer un membre", W("DELETE", "/settings/team/{tiers}"), ADMIN, tiers),
        ("cle API/MCP web  creer", W("POST", "/user/api-keys", {"name": "cle-matrice"}), TOUS, {}),
    )

def matrice(ids):
    a = comptes["A"]
    print("== Matrice role x action (oui = accepte, non = refuse)")
    for label, op, admis, option in cellules(ids):
        seen = []
        for name in ROLES:
            if name == "admin" and not admis:  # aucun role admis : le controle positif est « changer un role »
                continue
            lue = option.get("lecture")
            target = dict(a["mien"] if lue else objet(a))
            if option.get("tiers"):
                target["tiers"] = creer(a)[1]
            if "prepare" in option:
                sql(option["prepare"].format(**target))
            etat_de = option.get("etat") or partial(etat, a["org"])
            before = etat_de()
            code, text = op(comptes[name], target)
            wrote = etat_de() != before
            if name in admis:
                attendu = target["marque"] if lue == "marque" else lue
                good = code < 300 and (attendu in text if lue else wrote)
            else:
                refus = code in (401, 403) or (code == 400 and "denied" in text.lower())
                good = refus and not wrote
            seen.append(f"{name}={'oui' if code < 300 else 'non'}({code})")
            if not good:
                detail = f" {text[:300]!r}" if name == "admin" else ""
                failures.append(f"matrice {name}: {label}: HTTP {code} ecrit={wrote}{detail}")
        print(f"MATRICE {label:45} " + " ".join(seen))
    print("NOT_TESTED publication immediate (type=now) : elle viserait un vrai reseau social")
    print("NOT_TESTED connexion d'un nouveau canal, reglages IA de plateforme (super-admin), jeton OAuth pos_")
    print("NOT_TESTED routes absentes de cette matrice : PASS ne prouve pas qu'un Viewer ne peut rien ecrire")

def retrait():
    """Une cle creee par chaque role marche, puis ne marche plus quand la personne quitte l'organisation."""
    a, cible = comptes["A"], comptes["cible"]
    print("== Cle de chaque role, avant puis apres retrait de la personne")
    for name in ROLES:
        who = comptes[name]

        def essais():
            args = {"id": cible["post"]}
            return (
                ("REST", rest(who, "GET", "/posts?" + PERIODE)),
                ("session web", web(who, "GET", "/posts/" + cible["post"])),
                ("MCP session ouverte", mcp(who, "getPost", args)),
                ("MCP nouvelle session", mcp({"key": who["key"]}, "getPost", args)),
            )

        active = f'select count(*) from "ApiKey" where "userId"=\'{who["id"]}\' and "revokedAt" is null'
        before, keys = essais(), int(sql(active))
        ok(web(a, "DELETE", "/settings/team/" + who["id"]), "retrait " + name)
        after, left = essais(), int(sql(active))
        for (label, (avant, lu)), (_, (apres, reste)) in zip(before, after):
            print(f"RETRAIT {name:7} {label:20} avant={avant} apres={apres}")
            if not (avant == 200 and cible["marque"] in lu and apres in (401, 403) and cible["marque"] not in reste):
                failures.append(f"retrait {name}: {label}: avant={avant} apres={apres}")
        print(f"RETRAIT {name:7} cles actives en base avant={keys} apres={left}")
        if not keys or left:
            failures.append(f"retrait {name}: cles actives avant={keys} apres={left}")

def main():
    for name in "AB":
        body = {**identifiants(name), "company": f"org-{name}", "name": f"compte-{name}"}
        comptes[name] = session(name, "/auth/register", body)
        comptes[name]["mien"] = objet(comptes[name])
    a, b = comptes["A"], comptes["B"]
    comptes["cible"], mine = a["mien"], b["mien"]
    if a["org"] == b["org"]:
        sys.exit("A et B partagent une organisation")
    for label, got in (
        ("session web", web(b, "GET", "/posts/" + mine["post"])),
        ("cle REST", rest(b, "GET", "/posts?" + PERIODE)),
        ("cle MCP", mcp(b, "getPost", {"id": mine["post"]})),
    ):
        if got[0] != 200 or mine["marque"] not in got[1]:
            sys.exit(f"B ne lit pas ses donnees ({label}: HTTP {got[0]} {got[1][:600]!r}) : rien ne serait prouve")
    # Temoin du controle : une etiquette de B posee en base sur un post de A doit etre vue.
    cites, pair = liens(a["mien"]), f"'{a['mien']['post']}','{mine['tag']}'"
    sql(f'insert into "TagsPosts"("postId","tagId","updatedAt") values ({pair},now())')
    if not liens(a["mien"]) - cites:
        sys.exit("reference croisee posee en base non detectee : rien ne serait prouve")
    sql(f'delete from "TagsPosts" where ("postId","tagId")=({pair})')
    lectures()
    ecritures_web()
    ecritures_cles()
    roles()
    for f in failures:
        print("FAIL", f)
    print(f"BANC_ISOLATION={'FAIL' if failures else 'PASS'}")
    sys.exit(bool(failures))

if __name__ == "__main__":
    main()
