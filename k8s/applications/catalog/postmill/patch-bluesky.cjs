// PLT-1075 : correctif de l'adaptateur Bluesky de Postmill v2.0.0. A retirer quand l'amont corrige.
// @atproto/api passe un objet Request ; l'amont n'en garde que l'URL et perd methode, corps et
// en-tete Authorization : getProfile repond 401 et toute connexion finit en « Invalid credentials ».
// Usage : node patch-bluesky.cjs <adaptateur compile> <sortie>
// Texte introuvable (image montee de version) : copie sans changement, l'essai CI le signale.
const fs = require('node:fs');
const [src, dst] = process.argv.slice(2);
const avant = [
  "this.agentFetch = (input, init) => this.fetch(typeof input === 'string'",
  "            ? input",
  "            : input instanceof URL",
  "                ? input.href",
  "                : input.url, init, this.identifier);",
].join('\n');
const apres = [
  "this.agentFetch = async (input, init) => input instanceof Request",
  "            ? this.fetch(input.url, {",
  "                method: input.method,",
  "                headers: Object.fromEntries(input.headers),",
  "                ...(input.body ? { body: await input.arrayBuffer() } : {}),",
  "                signal: input.signal,",
  "                ...init,",
  "            }, this.identifier)",
  "            : this.fetch(input instanceof URL ? input.href : input, init, this.identifier);",
].join('\n');
const code = fs.readFileSync(src, 'utf8');
const trouve = code.split(avant).length === 2;
fs.writeFileSync(dst, trouve ? code.replace(avant, () => apres) : code);
console.log(trouve ? 'PATCH_BLUESKY=applique' : 'PATCH_BLUESKY=absent (adaptateur copie sans changement)');
