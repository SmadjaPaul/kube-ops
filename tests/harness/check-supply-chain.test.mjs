// Mutations de scripts/check-supply-chain.mjs : chaque règle doit refuser son cas. Dépôt jetable, faux registre local.
import assert from "node:assert/strict";
import { execFile, execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { after, before, test } from "node:test";

const script = new URL("../../scripts/check-supply-chain.mjs", import.meta.url).pathname;
const good = `sha256:${"a".repeat(64)}`;
const absent = `sha256:${"b".repeat(64)}`;
const dirs = [];
let registry;
let server, host, limited = 0;

before(async () => {
  // Le registre exige un jeton anonyme, comme Docker Hub et ghcr.io.
  registry = (req, res) => {
    const reply = (code, headers = {}, body = "") => { res.writeHead(code, headers); res.end(body); };
    if (req.url.startsWith("/token")) return reply(200, {}, JSON.stringify({ token: "anonyme" }));
    const realm = { "/v2/interne/": "http://10.0.0.1/token", "/v2/nom/": "https://argocd-server.argocd.svc/token", "/v2/illisible/": "::" }[req.url.match(/^\/v2\/\w+\//)?.[0]];
    if (realm) return reply(401, { "www-authenticate": `Bearer realm="${realm}"` });
    if (req.url.startsWith("/v2/renvoi/")) return reply(307, { location: "http://127.0.0.1:1/" });
    if (req.headers.authorization !== "Bearer anonyme") return reply(401, { "www-authenticate": `Bearer realm="http://${host}/token",service="faux"` });
    if (req.url.startsWith("/v2/lent/")) return; // accepte et ne répond jamais
    if (req.url.startsWith("/v2/limite/")) { limited += 1; return reply(429); }
    if (req.url.startsWith("/v2/reprise/")) { limited += 1; return reply(limited % 2 ? 503 : 200); }
    if (req.url.startsWith("/v2/prive/")) return reply(403);
    return reply(["1.0", "2.0", good].includes(req.url.split("/").pop()) ? 200 : 404, { "docker-content-digest": good });
  };
  server = createServer(registry);
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  host = `127.0.0.1:${server.address().port}`;
});
after(() => { server.close(); for (const dir of dirs) rmSync(dir, { recursive: true, force: true }); });

const manifest = (image) => `spec:\n  containers:\n    - name: app\n      image: ${image}\n`;
const lock = JSON.stringify({ packages: { "": {}, "node_modules/playwright": {} } });

async function check(files, env = {}) {
  const dir = mkdtempSync(join(tmpdir(), "supply-chain-"));
  dirs.push(dir);
  const git = (...args) => execFileSync("git", ["-c", "user.name=t", "-c", "user.email=t@example.invalid", ...args], { cwd: dir });
  const write = (entries) => { for (const [path, text] of Object.entries(entries)) { mkdirSync(dirname(join(dir, path)), { recursive: true }); writeFileSync(join(dir, path), text); } };
  git("init", "-q");
  // Une image absente du registre mais inchangée n'est pas interrogée.
  write({ "package.json": "{}", "package-lock.json": lock, "site/package-lock.json": lock.replace("playwright", "vite"), "k8s/app.yaml": manifest(`${host}/x/app:1.0`), "k8s/ancienne.yaml": manifest(`${host}/x/app:disparue`) });
  git("add", "-A"); git("commit", "-qm", "base");
  write(files);
  git("add", "-A"); git("commit", "-qm", "changement", "--allow-empty");
  return new Promise((resolve) => execFile("node", [script, dir], { env: { ...process.env, SUPPLY_CHAIN_BASE: "HEAD^", SUPPLY_CHAIN_HTTP_REGISTRY: host, SUPPLY_CHAIN_RETRY_MS: "10", NODE_USE_ENV_PROXY: "0", ...env } },
    (error, stdout, stderr) => resolve({ code: error?.code ?? 0, out: stdout + stderr })));
}
const verdict = async (files, code, pattern) => {
  const result = await check(files);
  assert.equal(result.code, code, result.out);
  assert.match(result.out, pattern);
};

test("dépôt sain : PASS", () => verdict({}, 0, /SUPPLY_CHAIN=PASS failures=0 images_changed=0/));

test("package.json sans lockfile : refusé", () => verdict({ "outil/package.json": "{}" }, 1, /outil\/package\.json : aucun lockfile/));

for (const [name, path, text] of [
  ["tag flottant", "k8s/a.yaml", "args:\n  - npx @playwright/mcp@latest --host x\n"],
  ["npx sans version", "scripts/a.sh", "npx -y cowsay bonjour\n"],
  ["npx en tableau", "k8s/a.yaml", 'command: ["npx", "-y", "cowsay"]\n'],
  ["npx en liste", "k8s/a.yaml", "command:\n  - npx\n  - -y\n  - cowsay\n"],
  ["plage de versions", "scripts/a.sh", "npx cowsay@^1.0.0\n"],
  ["paquet du lockfile, mais dans une image", "images/a/Dockerfile", "RUN npx playwright install\n"],
  ["npm install sans version", "images/a/Dockerfile", "RUN npm install -g cowsay\n"],
  ["paquet du lockfile d'un autre dossier", "scripts/a.sh", "npx vite build\n"],
  ["commande hors exception dans le fichier excepté", "images/gpt-researcher-nextjs/Dockerfile", "RUN npm install --legacy-peer-deps\nRUN npx cowsay@latest\n"],
  ["npm install sans lockfile", "images/a/Dockerfile", "RUN npm install --legacy-peer-deps\n"],
]) test(`${name} : refusé`, () => verdict({ [path]: text }, 1, /sans version exacte|tag flottant|utiliser npm ci/));

test("formes fixées ou commentées : acceptées", () => verdict({
  "scripts/a.sh": '# npx cowsay\nnpx -y cowsay@1.6.0\nnpx playwright test\nnpm exec --no -- remark .\nnpm install --prefix /opt "playwright@${VERSION}"\n',
  "images/a/Dockerfile": "RUN npm ci\n",
  ".github/workflows/a.yaml": "working-directory: site\nrun: npx vite build\n",
}, 0, /SUPPLY_CHAIN=PASS/));

for (const [name, path, text] of [
  ["tag absent", "k8s/app.yaml", () => manifest(`${host}/x/app:9.9`)],
  ["digest absent", "k8s/app.yaml", () => manifest(`${host}/x/app:1.0@${absent}`)],
  ["Kustomize", "k8s/kustomization.yaml", () => `images:\n  - name: app\n    newName: ${host}/x/app\n    newTag: "9.9"\n`],
  ["valeurs Helm", "k8s/values.yaml", () => `image:\n  registry: ${host}\n  repository: x/app\n  tag: "9.9"\n`],
  ["Dockerfile, étape", "images/a/Dockerfile", () => `FROM scratch AS base\nFROM base\nFROM ${host}/x/app:9.9\n`],
  ["Dockerfile", "images/a/Dockerfile", () => `FROM ${host}/x/app:9.9 AS build\n`],
]) test(`image, ${name} : refusée`, () => verdict({ [path]: text() }, 1, /n'existe pas dans/));

test("image présente : PASS", () => verdict({ "k8s/app.yaml": manifest(`${host}/x/app:2.0@${good}`) }, 0, /SUPPLY_CHAIN=PASS failures=0 images_changed=1/));

const digestTwice = (tag, digest) => `image:\n  registry: ${host}\n  repository: x/app\n  tag: 1.0@${tag}\n  digest: ${digest}\n`;
test("digest dans le tag et dans digest: : une seule référence", () => verdict({ "k8s/values.yaml": digestTwice(good, good) }, 0, /SUPPLY_CHAIN=PASS failures=0 images_changed=1/));
test("digest dans le tag, autre digest absent : refusé", () => verdict({ "k8s/values.yaml": digestTwice(good, absent) }, 1, /n'existe pas dans/));
test("tag et digest différents : avertissement", async () => {
  server.removeAllListeners("request");
  server.on("request", (req, res) => { res.writeHead(200, { "docker-content-digest": good }); res.end(); });
  try { await verdict({ "k8s/app.yaml": manifest(`${host}/x/app:1.0@${absent}`) }, 0, /::warning .*le tag désigne maintenant sha256:a+/); }
  finally { server.removeAllListeners("request"); server.on("request", registry); }
});
for (const [name, path, text] of [
  ["Deployment", "k8s/app.yaml", () => manifest(`${host}/x/app`)],
  ["Dockerfile", "images/a/Dockerfile", () => "FROM node AS build\nFROM build\n"],
]) test(`image sans tag, ${name} : FAIL`, () => verdict({ [path]: text() }, 1, /failures=1[\s\S]*image sans tag ni digest/));
for (const name of ["interne", "nom", "renvoi"])
  test(`adresse non publique, ${name} : jamais jointe, FAIL`, () => verdict({ "k8s/app.yaml": manifest(`${host}/${name}/app:1.0`) }, 1, /répond ADRESSE_REFUSEE/));
for (const name of ["10.0.0.1:5000", "localhost:5000", "harbor.lan", "HARBOR.LAN.", "registre.apps.svc"])
  test(`registre non public, ${name} : FAIL`, () => verdict({ "k8s/app.yaml": manifest(`${name}/app:1.0`) }, 1, /répond ADRESSE_REFUSEE/));
test("realm illisible : FAIL", () => verdict({ "k8s/app.yaml": manifest(`${host}/illisible/app:1.0`) }, 1, /répond ERR_INVALID_URL/));
test("aucun commit de comparaison : FAIL", async () => {
  const result = await check({}, { SUPPLY_CHAIN_BASE: "" });
  assert.equal(result.code, 1, result.out);
  assert.match(result.out, /git fetch origin main/);
});
test("accès refusé : FAIL", () => verdict({ "k8s/app.yaml": manifest(`${host}/prive/app:1.0`) }, 1, /répond 403/));
test("hôte introuvable : FAIL", () => verdict({ "k8s/app.yaml": manifest("registre.invalid/app:1.0") }, 1, /registre\.invalid répond ENOTFOUND/));
test("YAML illisible : FAIL", () => verdict({ "k8s/app.yaml": "a: [\n" }, 1, /YAML illisible/));
test("yq absent : FAIL", async () => {
  const bin = mkdtempSync(join(tmpdir(), "supply-chain-bin-"));
  dirs.push(bin);
  symlinkSync(process.execPath, join(bin, "node"));
  symlinkSync(execFileSync("sh", ["-c", "command -v git"], { encoding: "utf8" }).trim(), join(bin, "git"));
  const result = await check({}, { PATH: bin });
  assert.equal(result.code, 1, result.out);
  assert.match(result.out, /reason=yq_absent/);
});
test("503 puis réponse : PASS au second essai", () => { limited = 0; return verdict({ "k8s/app.yaml": manifest(`${host}/reprise/app:1.0`) }, 0, /SUPPLY_CHAIN=PASS/); });

const exempted = "images/gpt-researcher-nextjs/Dockerfile";
test("exception nommée : affichée avec sa raison", () => verdict({ [exempted]: "RUN npm install --legacy-peer-deps\n" }, 0, /EXCEPTION images\/gpt-researcher-nextjs\/Dockerfile : .+/));
test("exception devenue inutile : refusée", () => verdict({ [exempted]: "RUN npm ci\n" }, 1, /exception devenue inutile/));

for (const [name, image, env] of [["429", () => `${host}/limite/app:1.0`], ["délai dépassé", () => `${host}/lent/app:1.0`, { SUPPLY_CHAIN_TIMEOUT_MS: "200" }], ["connexion refusée", () => "127.0.0.1:1/app:1.0", { SUPPLY_CHAIN_HTTP_REGISTRY: "127.0.0.1:1" }]])
  test(`${name} : NOT_TESTED, jamais PASS`, async () => {
    const result = await check({ "k8s/app.yaml": manifest(image()) }, env);
    assert.equal(result.code, 0, result.out);
    assert.match(result.out, /::warning .*NOT_TESTED[\s\S]*SUPPLY_CHAIN=NOT_TESTED .*not_tested=1/);
    assert.doesNotMatch(result.out, /=PASS/);
  });
