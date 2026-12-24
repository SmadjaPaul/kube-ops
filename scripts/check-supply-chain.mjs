// Contrôle de la chaîne d'approvisionnement, joué par `npm run check`. Il refuse :
//   1. un package.json suivi par Git sans lockfile à côté ;
//   2. un paquet npm exécuté ou installé sans version exacte (npx, npm exec, npm install, tag flottant) ;
//   3. une image ajoutée ou changée sans tag ni digest, ou dont le tag ou le digest n'existe pas dans son registre.
// Règle 3 : hôte introuvable ou accès refusé = FAIL, sauf les dépôts privés de PRIVATE. 429, 5xx, délai ou coupure =
// second essai, puis NOT_TESTED affiché, jamais PASS : la limite d'un registre ne bloque pas une PR saine. Tag et digest qui diffèrent = avertissement. Aucun identifiant
// n'est envoyé, aucune image ni aucun paquet n'est téléchargé.
//
// Usage : node scripts/check-supply-chain.mjs [racine]
//   SUPPLY_CHAIN_BASE : commit de comparaison (défaut : merge-base avec origin/main ; sur main, le commit précédent).
//   SUPPLY_CHAIN_HTTP_REGISTRY, SUPPLY_CHAIN_RETRY_MS, SUPPLY_CHAIN_TIMEOUT_MS : hôte joint en http, pause du second essai
//   et délai de réponse, pour le test.
// Sortie : SUPPLY_CHAIN=PASS (0) | NOT_TESTED (0, avec un avertissement par image) | FAIL (1).
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";

const root = process.argv[2] ?? new URL("..", import.meta.url).pathname;
const run = (cmd, args, input) => execFileSync(cmd, args, { cwd: root, encoding: "utf8", input, stdio: ["pipe", "pipe", "pipe"], maxBuffer: 1 << 28 });
const lines = (text) => text.split("\n").filter(Boolean);
try { run("yq", ["--version"]); } catch { console.error("SUPPLY_CHAIN=FAIL reason=yq_absent"); process.exit(1); }
const tryRun = (...args) => { try { return run(...args); } catch { return null; } };

const tracked = lines(run("git", ["ls-files", "--cached", "--others", "--exclude-standard"])).filter((f) => existsSync(join(root, f)));
const read = (file) => readFileSync(join(root, file), "utf8");
const failures = [];
const untested = [];
const notes = [];

// Images privées de ce dépôt : la CI ne peut pas les lire, leur existence reste NOT_TESTED.
const PRIVATE = new Set(["ghcr.io/smadjapaul/factory-optio-pi", "ghcr.io/smadjapaul/orilue-api", "ghcr.io/smadjapaul/content-factory"]);
// Exceptions de la règle 2 : fichier → la seule commande admise et sa raison. Une exception devenue inutile est refusée.
const EXCEPTIONS = new Map([
  ["images/gpt-researcher-nextjs/Dockerfile", { command: "npm" + " install --legacy-peer-deps", reason: "le projet amont ne fournit pas de lockfile ; aucun manifeste n'utilise cette image" }],
]);
const usedExceptions = new Set();

// --- 1. lockfiles -------------------------------------------------------------
const lockNames = ["package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml", "yarn.lock", "bun.lock"];
const locked = new Map(); // dossier d'un package-lock.json → noms des paquets qu'il fixe
for (const file of tracked.filter((f) => /(^|\/)package\.json$/.test(f))) {
  const dir = file.slice(0, -"package.json".length);
  if (!lockNames.some((name) => tracked.includes(dir + name))) failures.push(`${file} : aucun lockfile à côté`);
}
for (const file of tracked.filter((f) => /(^|\/)package-lock\.json$/.test(f))) {
  locked.set(file.slice(0, -"package-lock.json".length), new Set(Object.keys(JSON.parse(read(file)).packages ?? {}).map((path) => path.replace(/^.*node_modules\//, ""))));
}

// --- 2. versions flottantes ---------------------------------------------------
const executed = /^(k8s|images|scripts|\.github)\/|^(mise\.toml|\.justfile|package\.json)$/;
const inImage = /^(k8s|images)\//; // hors d'un checkout : aucun lockfile du dépôt ne s'y applique
const exact = /^(@[^/@]+\/)?[^/@]+@(\d+\.\d+\.\d+[\w.+-]*|\$\{?\w+\}?)$/;
const valueFlags = new Set(["--prefix", "--registry", "--cache", "-C", "-w", "--workspace"]);
const floatingTag = new RegExp("[@\\w./-]+@" + "latest\\b");

function packagesOf(argText) {
  const args = argText.trim().split(/\s+/).filter(Boolean);
  const named = [], free = [];
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--no" || args[i] === "--no-install") return { local: true, named, free };
    if (args[i] === "-p" || args[i] === "--package") named.push(args[++i] ?? "");
    else if (args[i].startsWith("--package=")) named.push(args[i].slice(10));
    else if (valueFlags.has(args[i])) i++;
    else if (!args[i].startsWith("-")) free.push(args[i]);
  }
  return { local: false, named, free };
}

for (const file of tracked.filter((f) => executed.test(f) && !/\.(md|tgz|png|svg|sha256)$|(^|\/)package-lock\.json$/.test(f))) {
  const text = read(file)
    .replace(/^\s*(#|\/\/).*$/gm, "")
    .replace(/\\\n/g, " ")
    // Forme liste YAML : « - npx » puis un argument par ligne.
    .replace(/^\s*- ["']?(npx|bunx)["']?[ \t]*\n((?:\s*- .*\n?)+)/gm, (_, cmd, rest) => `${cmd} ${rest.replace(/^\s*- /gm, "").replace(/\n/g, " ")}\n`)
    .replace(/["'`,[\]]/g, " ");
  const refuse = (what, why) => {
    const command = what.trim().replace(/\s+/g, " ");
    if (EXCEPTIONS.get(file)?.command === command) return usedExceptions.add(file);
    return failures.push(`${file} : « ${command.slice(0, 100)} » ${why}`);
  };
  // Un lockfile ne vaut que là où la commande s'exécute : au-dessus du fichier, ou dans son `working-directory`.
  const workdirs = [...text.matchAll(/^\s*working-directory:\s*(\S+?)\/?\s*$/gm)].map((m) => `${m[1]}/`);
  const isLocked = (p) => !inImage.test(file) && [...locked].some(([dir, names]) => names.has(p) && (file.startsWith(dir) || workdirs.includes(dir)));
  for (const line of text.split("\n")) {
    if (floatingTag.test(line)) { refuse(line.match(floatingTag)[0], "suit un tag flottant"); continue; }
    for (const [cmd, args] of [...line.matchAll(/(?:^|[\s;&|(=:])(?:npx|bunx|pnpm dlx|yarn dlx|npm exec)\s+([^;&|)]+)/g)]) {
      const { local, named, free } = packagesOf(args);
      if (local) continue;
      const wanted = named.length ? named : free.slice(0, 1);
      if (wanted.some((p) => !exact.test(p) && !isLocked(p))) refuse(cmd, "exécute un paquet sans version exacte");
    }
    for (const [cmd, args] of [...line.matchAll(/(?:^|[\s;&|(=:])npm\s+(?:install|i|add)(?=\s|$)([^;&|)]*)/g)]) {
      const { free } = packagesOf(args);
      if (free.some((p) => !exact.test(p) && !/^[./]/.test(p))) refuse(cmd, "installe un paquet sans version exacte");
      else if (!free.length && inImage.test(file)) refuse(cmd, "n'applique pas de lockfile : utiliser npm ci");
    }
  }
}

for (const [file, { reason }] of EXCEPTIONS) {
  if (usedExceptions.has(file)) notes.push(`EXCEPTION ${file} : ${reason}`);
  else if (tracked.includes(file)) failures.push(`${file} : exception devenue inutile, la retirer`);
}

// --- 3. images changées -------------------------------------------------------
function imagesOf(file, text) { // null : illisible
  const refs = new Set();
  if (/(^|\/)Dockerfile(\.[\w-]+)?$/.test(file)) {
    const stages = new Set(["scratch"]);
    for (const [, ref, stage] of text.matchAll(/^FROM\s+(?:--\S+\s+)*(\S+)(?:\s+AS\s+(\S+))?/gim)) {
      if (!stages.has(ref.toLowerCase()) && !ref.includes("$")) refs.add(ref);
      if (stage) stages.add(stage.toLowerCase());
    }
    return refs;
  }
  const json = tryRun("yq", ["-o=json", "-I=0", "."], text);
  if (json === null) return null;
  // Un tag peut déjà porter son digest (« 1.2@sha256:… ») : le champ `digest` n'est alors pas collé derrière.
  const join3 = (name, tag, digest) => `${name}${tag ? `:${tag}` : ""}${digest && !String(tag ?? "").includes("@") ? `@${digest}` : ""}`;
  const addRef = (name, tag, digest) => {
    refs.add(join3(name, tag, digest));
    if (digest && String(tag ?? "").includes("@") && !tag.endsWith(`@${digest}`)) refs.add(join3(name, "", digest));
  };
  const visit = (node, key = "") => {
    if (Array.isArray(node)) {
      for (const item of node) {
        if (key === "images" && item?.name && (item.newTag || item.digest)) addRef(item.newName ?? item.name, item.newTag, item.digest);
        visit(item, key);
      }
    } else if (node && typeof node === "object") {
      if (node.tag || node.digest) {
        if (typeof node.repository === "string") addRef((node.registry ? `${node.registry}/` : "") + node.repository, node.tag, node.digest);
        else if (/image$/i.test(key)) refs.add(`?${join3("", node.tag, node.digest)}`);
      }
      for (const [k, v] of Object.entries(node)) {
        if (/^image(Name)?$/.test(k) && typeof v === "string" && /^[^{$\s]+$/.test(v)) refs.add(v);
        visit(v, k);
      }
    }
  };
  for (const doc of lines(json)) visit(JSON.parse(doc));
  return refs;
}

function parseRef(ref) {
  const [, path, tag, digest] = ref.match(/^([^@]+?)(?::([^:/@]+))?(?:@(.+))?$/) ?? [];
  if (!path) return null;
  const first = path.split("/")[0];
  const hosted = path.includes("/") && /[.:]|^localhost$/.test(first);
  let host = hosted ? first : "docker.io";
  let name = hosted ? path.slice(first.length + 1) : path;
  if (host === "docker.io" || host === "index.docker.io") {
    host = "registry-1.docker.io";
    if (!name.includes("/")) name = `library/${name}`;
  }
  return { host, name, tag, digest, wanted: [tag, digest].filter(Boolean) };
}

const accept = ["application/vnd.oci.image.index.v1+json", "application/vnd.oci.image.manifest.v1+json",
  "application/vnd.docker.distribution.manifest.list.v2+json", "application/vnd.docker.distribution.manifest.v2+json"].join(", ");

// Seulement du https vers un nom public, à chaque redirection aussi : un registre ne choisit pas une adresse interne.
const testRegistry = process.env.SUPPLY_CHAIN_HTTP_REGISTRY;
const internalSuffixes = new Set(["local", "localhost", "internal", "lan", "home", "arpa", "svc"]);
function isPublic(hostname) { // une adresse IP finit par un chiffre ou un crochet
  const labels = hostname.replace(/\.$/, "").split(".");
  return labels.length > 1 && /^[a-z]/.test(labels.at(-1)) && !internalSuffixes.has(labels.at(-1));
}
async function request(url, options = {}, hops = 3) {
  if (!(url.protocol === "https:" && isPublic(url.hostname)) && !(url.protocol === "http:" && url.host === testRegistry)) return { status: "ADRESSE_REFUSEE" };
  const res = await fetch(url, { ...options, redirect: "manual", signal: AbortSignal.timeout(Number(process.env.SUPPLY_CHAIN_TIMEOUT_MS ?? 15000)) });
  const location = res.status >= 300 && res.status < 400 && res.headers.get("location");
  if (!location || !hops) return res;
  const next = new URL(location, url);
  const { authorization, ...headers } = options.headers ?? {};
  return request(next, { ...options, headers: authorization && next.origin === url.origin ? { ...headers, authorization } : headers }, hops - 1);
}

async function manifest(host, name, reference) {
  const url = new URL(`${host === testRegistry ? "http" : "https"}://${host}/v2/${name}/manifests/${reference}`);
  const head = (token) => request(url, { method: "HEAD", headers: { accept, ...(token ? { authorization: `Bearer ${token}` } : {}) } });
  let res = await head();
  if (res.status === 401) {
    const challenge = Object.fromEntries([...(res.headers.get("www-authenticate") ?? "").matchAll(/(\w+)="([^"]*)"/g)].map((m) => [m[1], m[2]]));
    if (!challenge.realm) return { status: 401 };
    const realm = new URL(challenge.realm);
    if (challenge.service) realm.searchParams.set("service", challenge.service);
    realm.searchParams.set("scope", `repository:${name}:pull`);
    const auth = await request(realm);
    if (!auth.ok) return { status: auth.status };
    const body = await auth.json();
    res = await head(body.token ?? body.access_token);
  }
  return { status: res.status, digest: res.headers?.get("docker-content-digest") };
}

const transient = (status) => status === 429 || status >= 500 || (typeof status === "string" && !["ENOTFOUND", "ADRESSE_REFUSEE", "ERR_INVALID_URL"].includes(status));
async function lookup(...args) {
  for (let attempt = 1; ; attempt++) {
    let result;
    try { result = await manifest(...args); } catch (error) { result = { status: error.cause?.code ?? (typeof error.code === "string" ? error.code : error.name) }; }
    if (!transient(result.status) || attempt === 2) return result;
    await new Promise((resolve) => setTimeout(resolve, Number(process.env.SUPPLY_CHAIN_RETRY_MS ?? 5000)));
  }
}

const head = run("git", ["rev-parse", "HEAD"]).trim();
let base = process.env.SUPPLY_CHAIN_BASE || tryRun("git", ["merge-base", "HEAD", "origin/main"])?.trim();
if (base === head && !run("git", ["status", "--porcelain"]).trim()) base = tryRun("git", ["rev-parse", "HEAD^"])?.trim();
const changed = new Map(); // image -> fichier
if (!base) failures.push("images : aucun commit de comparaison ; lancer « git fetch origin main »");
else {
  const candidates = [...lines(run("git", ["diff", "--name-only", "--diff-filter=d", base])), ...lines(run("git", ["ls-files", "--others", "--exclude-standard"]))]
    .filter((f) => /^(k8s|images|\.github)\//.test(f) && !/\/charts\//.test(f) && /\.ya?ml$|(^|\/)Dockerfile(\.[\w-]+)?$/.test(f));
  for (const file of new Set(candidates)) {
    const now = imagesOf(file, read(file));
    if (now === null) { failures.push(`${file} : YAML illisible, images non lues`); continue; }
    const before = tryRun("git", ["show", `${base}:${file}`]);
    const old = (before !== null && imagesOf(file, before)) || new Set();
    for (const ref of now) if (!old.has(ref)) changed.set(ref, file);
  }
}

await Promise.all([...changed].map(async ([ref, file]) => {
  if (ref.startsWith("?")) return untested.push(`${file} : ${ref.slice(1)}, dépôt d'image fixé par le chart`);
  const image = parseRef(ref);
  if (!image) return failures.push(`${file} : référence d'image illisible ${ref}`);
  if (!image.wanted.length) return failures.push(`${file} : ${ref}, image sans tag ni digest`);
  for (const wanted of image.wanted) {
    const { status, digest } = await lookup(image.host, image.name, wanted);
    const answer = `${file} : ${ref}, ${image.host} répond ${status} pour « ${wanted} »`;
    if (status === 404) failures.push(`${file} : ${ref}, « ${wanted} » n'existe pas dans ${image.host}`);
    else if (transient(status) || (PRIVATE.has(`${image.host}/${image.name}`) && [401, 403].includes(status))) untested.push(answer);
    else if (status !== 200) failures.push(answer);
    else if (wanted === image.tag && image.digest && digest && digest !== image.digest) notes.push(`${file} : ${ref}, le tag désigne maintenant ${digest}`);
  }
}));

for (const message of notes) console.log(`::warning title=Chaîne d'approvisionnement::${message}`);
for (const message of untested) console.log(`::warning title=Image non vérifiée::NOT_TESTED ${message}`);
for (const message of failures) console.error(`FAIL ${message}`);
const verdict = failures.length ? "FAIL" : untested.length ? "NOT_TESTED" : "PASS";
console.log(`SUPPLY_CHAIN=${verdict} failures=${failures.length} images_changed=${changed.size} not_tested=${untested.length}`);
process.exitCode = failures.length ? 1 : 0;
