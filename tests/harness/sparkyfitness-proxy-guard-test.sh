#!/usr/bin/env bash
# frontend-guard.yaml (SparkyFitness) : le garde est branché dans le proxy public et la passerelle n'atteint que /mcp.
# Avec nginx présent, le fichier est joué sur un nginx jetable (socket Unix, amont factice) ; sinon GARDE_NGINX=NOT_TESTED.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."
work="$(mktemp -d)"
trap '[ -f "$work/pid" ] && kill "$(cat "$work/pid")" 2>/dev/null; rm -rf "$work"' EXIT

python3 - "$work" <<'PY'
import sys, yaml
app = yaml.safe_load(open("k8s/bootstrap/argocd-root/personal-sparkyfitness-application.yaml"))
front = app["spec"]["source"]["helm"]["valuesObject"]["frontend"]
cm = yaml.safe_load(open("k8s/optional/sparkyfitness/frontend-guard.yaml"))
assert front["extraEnv"]["NGINX_ACCESS_LOG"] == "/dev/stdout; include /etc/nginx/sparky-guard/guard.conf", "include"
assert front["extraVolumes"] == [{"name": "guard", "configMap": {"name": cm["metadata"]["name"]}}], "volume"
assert front["extraVolumeMounts"] == [{"name": "guard", "mountPath": "/etc/nginx/sparky-guard", "readOnly": True}], "montage"
assert front["readinessProbe"]["httpGet"]["path"] == "/assets/__garde", "sonde"
server = next(d for d in yaml.safe_load_all(open("k8s/optional/sparkyfitness/networkpolicy.yaml"))
              if d["metadata"]["name"] == "sparkyfitness-server")
gateway = [r for r in server["spec"]["ingress"]
           if any(e["matchLabels"].get("app") == "mcp-gateway" for e in r["fromEndpoints"])]
assert len(gateway) == 1 and [p["rules"]["http"] for p in gateway[0]["toPorts"]] == [
    [{"method": m, "path": "/mcp"} for m in ("POST", "GET", "DELETE")]], "L7 de la passerelle"
open(f"{sys.argv[1]}/guard.conf", "w").write(cm["data"]["guard.conf"])
PY

if ! command -v nginx >/dev/null 2>&1; then
  echo "SPARKYFITNESS_PROXY_GUARD=PASS GARDE_NGINX=NOT_TESTED (nginx absent)"
  exit 0
fi
# Mêmes emplacements que le modèle de l'image : `^~ /api/`, `^~ /mcp`, `/assets/` en fichiers, reste en SPA.
cat >"$work/nginx.conf" <<EOF_CONF
pid $work/pid;
events {}
http {
  client_body_temp_path $work/body; proxy_temp_path $work/proxy; fastcgi_temp_path $work/f;
  uwsgi_temp_path $work/u; scgi_temp_path $work/s;
  server {
    listen unix:$work/http.sock;
    root $work/root;
    location ^~ /api/ { return 200 "amont"; }
    location ^~ /mcp { return 200 "amont"; }
    location /assets/ { try_files \$uri =404; }
    location / { return 200 "amont"; }
    access_log off; include $work/guard.conf;
  }
}
EOF_CONF
nginx -c "$work/nginx.conf" -e "$work/error.log" || { cat "$work/error.log" >&2; exit 1; }

python3 - "$work/http.sock" <<'PY'
import socket, sys, time
def status(path, headers=()):
    for _ in range(50):
        try:
            s = socket.socket(socket.AF_UNIX); s.settimeout(5); s.connect(sys.argv[1]); break
        except OSError:
            time.sleep(0.1)
    s.sendall(("GET %s HTTP/1.1\r\nHost: x\r\nConnection: close\r\n" % path
               + "".join("%s: %s\r\n" % h for h in headers) + "\r\n").encode("latin-1"))
    return int(s.recv(200).split()[1])
bad = []
def want(code, path, headers=()):
    got = status(path, headers)
    if got != code:
        bad.append((path, [h[0] for h in headers], got, code))
user, agent, session = "u" * 64, "sfassistant_" + "a" * 64, "t" * 32
for path in ("/api/auth/list-sessions", "/api/auth/list-sessions/", "/api/auth/List-Sessions", "/API/AUTH/LIST-SESSIONS",
             "/api//auth///list-sessions", "//api/auth/list-sessions", "/api/auth/list%2Dsessions",
             "/api/auth/%6Cist-sessions", "/api/auth%2Flist-sessions", "/api/auth/x/../list-sessions",
             "/api/auth\\list-sessions", "/api/auth/x\\..\\list-sessions", "/api/auth/list-sessions?x=1"):
    for headers in ((), [("x-api-key", user)], [("Cookie", "a=b")]):
        want(403, path, headers)
for path in ("/", "/mcp", "/api/measurements", "/api/external-providers", "/health-data/x", "/api/auth/get-session"):
    for headers in ([("x-api-key", agent)], [("X-API-KEY", agent)], [("Authorization", "Bearer " + agent)],
                    [("x-api-key", user), ("x-api-key", agent)]):
        want(403, path, headers)
for path in ("/api/admin/backup/list", "/api/admin", "/api//admin/users", "/api/%61dmin/users", "/api\\admin\\users",
             "/api/external-providers/user/x", "/api/external-providers//user/x", "/api/external-providers\\user\\x"):
    want(403, path, [("x-api-key", user)])
    want(403, path, [("Authorization", "Bearer " + user)])
    want(200, path, [("Authorization", "Bearer " + session)]) if "\\" not in path else None
uuid = "c67fdb7e-afea-4958-9647-0ce2f6c1cbcc"
for path in ("/api/external-providers/" + uuid, "/api/external-providers/" + uuid.upper().replace("-", ""),
             "/api/external-providers/%7B" + uuid + "%7D", "/api//external-providers//" + uuid,
             "/api/external-providers\\" + uuid, "/api/external-providers/types/../" + uuid,
             "/api/external-providers/%63" + uuid[1:]):
    want(403, path, [("x-api-key", user)])
    want(403, path, [("Authorization", "Bearer " + user)])
    want(200, path, [("Authorization", "Bearer " + session)]) if "\\" not in path else None
    want(200, path, [("Cookie", "a=b")]) if "\\" not in path else None
# Seule l'URI brute nomme la zone refusée : nginx la normalise ailleurs, SparkyFitness reçoit l'originale.
want(403, "/api/admin/../x", [("x-api-key", user)])
want(403, "/api/external-providers/x/../../y", [("x-api-key", user)])
for path in ("/mcp", "/api/measurements", "/api/external-providers", "/api/external-providers/",
             "/api/external-providers/types", "/api/external-providers/types?x=1", "/api/auth/get-session"):
    want(200, path, [("x-api-key", user)])
want(204, "/assets/__garde")
assert not bad, bad
PY
echo "SPARKYFITNESS_PROXY_GUARD=PASS GARDE_NGINX=PASS"
