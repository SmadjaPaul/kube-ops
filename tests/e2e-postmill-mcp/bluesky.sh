#!/usr/bin/env bash
# Essai du correctif Bluesky (PLT-1075) sur l'image epinglee : echec sans lui, connexion avec lui.
# Si l'image d'origine se connecte, l'amont a corrige : retirer patch-bluesky.cjs et ses montages.
set -euo pipefail
cd "$(dirname "$0")/../.."
app=k8s/applications/catalog/postmill
image=$(grep -oE 'ghcr.io/postmill-ai/postmill-app:[^" ]+@sha256:[0-9a-f]{64}' $app/deployment.yaml | head -1)
adapter=/app/apps/backend/dist/libraries/providers/bluesky/src/v1/social.adapter.js
grep -qF "mountPath: $adapter, subPath: bluesky.js" $app/deployment.yaml
out=$(mktemp -d); chmod 777 "$out"
run() { docker run --rm --network none --read-only --tmpfs /tmp --user 1000:1000 --entrypoint node "$@"; }
run -v "$PWD/$app/patch-bluesky.cjs:/patch/patch-bluesky.cjs:ro" -v "$out:/patched" "$image" \
  /patch/patch-bluesky.cjs $adapter /patched/bluesky.js | tee "$out/log"
grep -qx 'PATCH_BLUESKY=applique' "$out/log"
echo "== nginx.conf : copie de l'image, seul ecart voulu proxy_cookie_domain"
docker run --rm --network none --entrypoint cat "$image" /app/docker/nginx.prod.conf >"$out/amont.conf"
# Directives seules : commentaires et lignes vides ignores. En cas d'echec, recopier le fichier de l'image.
cookie='^[[:space:]]*proxy_cookie_domain smadja\.dev postmill\.smadja\.dev;$'
directives() { grep -vE '^[[:space:]]*(#|$)' "$1"; }
grep -q "$cookie" $app/nginx.conf
diff <(directives "$out/amont.conf") <(directives $app/nginx.conf | grep -v "$cookie")
essai="$PWD/tests/e2e-postmill-mcp/bluesky.cjs:/essai/bluesky.cjs:ro"
echo "== Image d'origine"
run -v "$essai" "$image" --experimental-require-module /essai/bluesky.cjs echec
echo "== Image corrigee"
run -v "$essai" -v "$out/bluesky.js:$adapter:ro" "$image" --experimental-require-module /essai/bluesky.cjs connecte
