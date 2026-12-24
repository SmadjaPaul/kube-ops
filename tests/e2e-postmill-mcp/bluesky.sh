#!/usr/bin/env bash
# Essai des correctifs Bluesky (PLT-1075, PLT-1086) sur l'image epinglee : defauts sans eux, absents avec.
# Si l'image d'origine se connecte, l'amont a corrige : retirer patch-bluesky.cjs et ses montages.
set -euo pipefail
cd "$(dirname "$0")/../.."
app=k8s/applications/catalog/postmill
image=$(grep -oE 'ghcr.io/postmill-ai/postmill-app:[^" ]+@sha256:[0-9a-f]{64}' $app/deployment.yaml | head -1)
adapter=/app/apps/backend/dist/libraries/providers/bluesky/src/v1/social.adapter.js
filtre=/app/apps/backend/dist/libraries/nestjs-libraries/src/integrations/integration.missing.scopes.js
grep -qF "mountPath: $adapter, subPath: bluesky.js" $app/deployment.yaml
grep -qF "mountPath: $filtre, subPath: scopes-filter.js" $app/deployment.yaml
out=$(mktemp -d); chmod 777 "$out"
run() { docker run --rm --network none --read-only --tmpfs /tmp --user 1000:1000 --entrypoint node "$@"; }
run -v "$PWD/$app/patch-bluesky.cjs:/patch/patch-bluesky.cjs:ro" -v "$out:/patched" "$image" \
  /patch/patch-bluesky.cjs $adapter /patched/bluesky.js $filtre /patched/scopes-filter.js | tee "$out/log"
[ "$(grep -c '^PATCH_BLUESKY=applique ' "$out/log")" = 2 ]
echo "== nginx.conf : copie de l'image, seuls ecarts voulus : cookie, deux routes fermees et lien code source"
docker run --rm --network none --entrypoint cat "$image" /app/docker/nginx.prod.conf >"$out/amont.conf"
# Directives seules : commentaires et lignes vides ignores. En cas d'echec, recopier le fichier de l'image.
cookie='^[[:space:]]*proxy_cookie_domain smadja\.dev postmill\.smadja\.dev;$'
directives() { grep -vE '^[[:space:]]*(#|$)' "$1" | sed 's/^[[:space:]]*//'; }
fermees='location ~* ^/api/(autopost/send|integrations/moltbook/register)/?$ { return 403; }'
grep -q "$cookie" $app/nginx.conf
# PLT-1089 : les directives du lien « Code source » et de sa compression (essai : code-source.sh).
lien="^(proxy_set_header Accept-Encoding \"\";|gzip_proxied any;|gzip_comp_level 6;|gzip_types .* text/x-component .* font/ttf;|sub_filter '</body>' .*</a></body>';)\$"
[ "$(directives $app/nginx.conf | grep -cE "$lien")" = 5 ]
diff <(directives "$out/amont.conf") <(directives $app/nginx.conf | grep -v "$cookie" | grep -vxF "$fermees" | grep -vE "$lien")
# Sans amont : 403 = ferme par nginx, 502 = transmis (creation d'autopost).
codes=$(run -v "$PWD/$app/nginx.conf:/essai/nginx.conf:ro" --entrypoint sh "$image" -c 'mkdir /tmp/nginx
  nginx -c /essai/nginx.conf >/dev/null 2>&1 &
  node -e "setTimeout(async()=>{for(const p of process.argv.slice(1))console.log((await fetch(\"http://127.0.0.1:5000/api/\"+p,{method:\"POST\"})).status)},2000)" \
    AutoPost/send/ integrations/moltbook/register autopost')
[ "$(echo $codes)" = "403 403 502" ] || { echo "nginx.conf : codes $codes, attendu 403 403 502"; exit 1; }
essai="$PWD/tests/e2e-postmill-mcp/bluesky.cjs:/essai/bluesky.cjs:ro"
echo "== Image d'origine"
run -v "$essai" "$image" --experimental-require-module /essai/bluesky.cjs origine
echo "== Image corrigee"
run -v "$essai" -v "$out/bluesky.js:$adapter:ro" -v "$out/scopes-filter.js:$filtre:ro" "$image" \
  --experimental-require-module /essai/bluesky.cjs corrige | tee "$out/essai"
# Les journaux ne doivent jamais porter le mot de passe.
! grep -q 'mot-de-passe-factice' "$out/essai"
