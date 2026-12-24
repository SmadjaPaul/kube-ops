#!/usr/bin/env bash
# PLT-1089 : le lien « Code source » (AGPL) est dans la page de connexion servie par la vraie image avec
# notre nginx.conf, absent avec celui de l'image. Si l'amont change ses pages et que le lien disparait,
# cet essai echoue. Aucun reseau, aucune base, aucun compte.
set -euo pipefail
cd "$(dirname "$0")/../.."
app=k8s/applications/catalog/postmill
image=$(grep -oE 'ghcr.io/postmill-ai/postmill-app:[^" ]+@sha256:[0-9a-f]{64}' $app/deployment.yaml | head -1)
# La page annonce le commit de l'image executee.
docker image inspect "$image" >/dev/null 2>&1 || docker pull -q "$image" >/dev/null
revision=$(docker image inspect "$image" --format '{{index .Config.Labels "org.opencontainers.image.revision"}}')
grep -qF "/tree/$revision)" docs/postmill-code-source.md ||
  { echo "POSTMILL_LIEN=FAIL la page n'annonce pas le commit de l'image : $revision"; exit 1; }

docker run --rm --network none --read-only --tmpfs /tmp --tmpfs /app/apps/frontend/.next/cache:mode=1777 \
  --user 1000:1000 -e HOME=/tmp -e NEXT_PUBLIC_BACKEND_URL=http://localhost:5000/api -v "$PWD/$app/nginx.conf:/essai/nginx.conf:ro" --entrypoint bash "$image" -c '
  set -eu
  mkdir /tmp/nginx
  (cd /app/apps/frontend && /app/node_modules/.bin/next start -H 127.0.0.1 -p 4200 >/tmp/next.log 2>&1) &
  sed "s/listen 5000;/listen 5001;/; s#nginx/nginx.pid#nginx/origine.pid#" /app/docker/nginx.prod.conf >/tmp/origine.conf
  nginx -c /tmp/origine.conf >/tmp/origine.log 2>&1 &
  nginx -c /essai/nginx.conf >/tmp/nginx.log 2>&1 &
  node -e "$0" || { tail -20 /tmp/next.log /tmp/nginx.log; exit 1; }
' '
const page = async (port) => {
  for (let i = 0; i < 90; i++) {
    try {
      const r = await fetch(`http://127.0.0.1:${port}/auth/login`, { headers: { "accept-encoding": "gzip" }, signal: AbortSignal.timeout(60000) });
      if (r.status === 200) return r.text();
    } catch {}
    await new Promise((f) => setTimeout(f, 2000));
  }
  throw new Error(`page de connexion sans reponse 200 sur ${port}`);
};
(async () => {
  const lien = /<a id="code-source" href="https:\/\/github\.com\/SmadjaPaul\/kube-ops\/blob\/main\/docs\/postmill-code-source\.md"[^>]*>Code source \(AGPL\)<\/a><\/body>/g;
  const compte = (html) => (html.match(lien) || []).length;
  const origine = await page(5001);
  const corrige = await page(5000);
  // La compression que Next faisait reste faite par nginx, meme derriere un proxy (Via).
  const sans = [];
  for (const [chemin, entetes] of [["/auth/login", { accept: "text/html" }], ["/favicon.ico", {}], ["/auth/login?_rsc=1", { rsc: "1" }]]) {
    const r = await fetch(`http://127.0.0.1:5000${chemin}`, { headers: { ...entetes, via: "1.1 essai", "accept-encoding": "gzip" } });
    await r.arrayBuffer();
    if (r.headers.get("content-encoding") !== "gzip") sans.push(`${chemin}:${r.status}`);
  }
  if (sans.length) console.log(`POSTMILL_LIEN=FAIL sans compression : ${sans.join(" ")}`);
  const ok = !origine.includes("code-source") && compte(corrige) === 1 && !sans.length;
  console.log(`POSTMILL_LIEN=${ok ? "PASS" : "FAIL (lien absent si amont change, ou compression perdue)"} origine=${compte(origine)} corrige=${compte(corrige)}`);
  process.exit(ok ? 0 : 1);
})().catch((e) => { console.error(`POSTMILL_LIEN=FAIL ${e.message}`); process.exit(1); });
'
