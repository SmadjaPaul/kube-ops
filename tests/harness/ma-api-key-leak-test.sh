#!/usr/bin/env bash
# PRD-98 : l'url de correspondance construite par le parsers.py en service ne doit pas porter le
# jeton Polyfin (`api_key`/`apiKey`) : c'est elle que l'API MA rend (`provider_mappings[].url`
# de `music/item_by_uri`). Aucun fichier de MA n'est remplace : le test telecharge parsers.py au
# tag amont de la version lue dans deployment.yaml, refuse tout montage sous /app, execute ce code
# (l'expression `url=` de parse_track et set_api_key) avec un faux client, puis juge la reponse
# avec le meme classement que le diagnostic live (scripts/ma-polyfin-availability.py).
# Temoin negatif : la forme 2.10.8 (`client.audio_url(...)`) doit etre refusee.
# Reseau requis (job CI `contrats`) : telechargement ou version illisible = echec.
# Usage : ma-api-key-leak-test.sh [parsers.py] (avec un argument : juge ce fichier seul).
# Limite : source du tag, pas le contenu de l'image ; ne couvre ni les lignes deja stockees dans
# library.db ni le runtime (voir le runbook).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="$ROOT/k8s/applications/automation/music-assistant"
PARSERS="${1:-}"

fail() { echo "MA_API_KEY_LEAK_TEST=FAIL $*" >&2; exit 1; }

if [ "$#" -eq 0 ]; then
  if grep -rqE 'mountPath: */app(/|$)' "$APP"; then
    fail "un montage sous /app remplace le code de l'image : le test ne juge plus le code en service"
  fi
  version="$(sed -nE 's#^ *image: ghcr\.io/music-assistant/server:([0-9]+\.[0-9]+\.[0-9]+)@sha256:.*#\1#p' "$APP/deployment.yaml")"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version MA illisible dans deployment.yaml"
  PARSERS="$(mktemp)"
  trap 'rm -f "$PARSERS"' EXIT
  url="https://raw.githubusercontent.com/music-assistant/server/$version/music_assistant/providers/jellyfin/parsers.py"
  curl --retry 5 -fsSL -o "$PARSERS" "$url" || fail "telechargement de parsers.py $version impossible"
fi

python3 -I - "$PARSERS" "$ROOT/scripts/ma-polyfin-availability.py" <<'PY'
import ast, importlib.util, sys, urllib.parse

parsers, diagnostic = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("diag", diagnostic)
diag = importlib.util.module_from_spec(spec)
spec.loader.exec_module(diag)
SECRET = "jeton-factice-de-test"


class Client:
    """Faux client aiojellyfin : audio_url ajoute le jeton, comme l'amont."""

    base_url = "http://polyfin.invalid"

    def audio_url(self, item_id):
        return f"{self.base_url}/Audio/{item_id}/universal?api_key={SECRET}"


def fail(message):
    sys.exit(f"MA_API_KEY_LEAK_TEST=FAIL {message}")


def function(tree, name):
    found = [n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == name]
    return found[0] if len(found) == 1 else fail(f"fonction {name} introuvable")


def mapping_url(source):
    """Execute l'expression `url=` du ProviderMapping construit par parse_track."""
    exprs = [kw.value for call in ast.walk(function(ast.parse(source), "parse_track"))
             if isinstance(call, ast.Call) and getattr(call.func, "id", None) == "ProviderMapping"
             for kw in call.keywords if kw.arg == "url"]
    if len(exprs) != 1:
        fail("parse_track ne construit pas exactement une url de correspondance")
    code = compile(ast.Expression(exprs[0]), parsers, "eval")
    return eval(code, {"client": Client(), "jellyfin_track": {"Id": "1b2c"}, "ITEM_KEY_ID": "Id"})


def verdict(url):
    doc = {"providers": [{"domain": "jellyfin", "instance_id": "i", "enabled": True, "status": "loaded"}],
           "item": {"provider_mappings": [{"provider_domain": "jellyfin", "provider_instance": "i",
                                           "available": True, "url": url}]}}
    return diag.classify(doc, "i")[0]


with open(parsers, encoding="utf-8") as handle:
    source = handle.read()
url = mapping_url(source)
if verdict(url) != "AVAILABLE" or SECRET in url:
    fail("l'url de correspondance porte le jeton : l'API MA le rendrait a ses clients")

scope = {name: getattr(urllib.parse, name) for name in ("parse_qsl", "urlencode", "urlsplit", "urlunsplit")}
exec(compile(ast.Module([function(ast.parse(source), "set_api_key")], []), parsers, "exec"), scope)
cleaned = scope["set_api_key"](f"http://polyfin.invalid/i?api_key={SECRET}&apiKey={SECRET}&w=1", None)
if SECRET in cleaned or "w=1" not in cleaned:
    fail("set_api_key(url, None) ne retire pas le jeton")

leaking = source.replace('url=f"{client.base_url}/web/#/details?id={jellyfin_track[ITEM_KEY_ID]}"',
                         "url=client.audio_url(jellyfin_track[ITEM_KEY_ID])")
if leaking == source or verdict(mapping_url(leaking)) != "API_KEY_LEAK":
    fail("temoin negatif : la forme 2.10.8 n'est pas detectee")
print("MA_API_KEY_LEAK_TEST=PASS url de correspondance sans jeton ; temoin 2.10.8 refuse")
PY
