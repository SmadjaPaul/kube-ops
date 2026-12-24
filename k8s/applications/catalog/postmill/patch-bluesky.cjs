// PLT-1075, PLT-1086 : correctifs Bluesky de Postmill v2.0.0. A retirer quand l'amont corrige.
// AGPL-3.0, fichiers modifies par nous le 24/12/2026 (points 1 a 3).
// 1. Adaptateur : @atproto/api passe un objet Request ; l'amont n'en garde que l'URL et perd methode,
//    corps et en-tete Authorization, donc aucune connexion n'aboutit.
// 2. Adaptateur : tout echec (refus, double facteur, URL sans https, reseau) donnait « Invalid
//    credentials ». Le motif est dit ; identifiant et mot de passe ne sont jamais journalises.
// 3. Filtre d'erreur : le serveur repond {msg}, le formulaire des reglages lit {message} et affichait
//    « Could not connect to the platform » quel que soit le motif.
// Usage : node patch-bluesky.cjs <fichier compile> <sortie> [<fichier> <sortie>...]
// Texte introuvable (image montee de version) : copie sans changement, l'essai CI le signale.
const fs = require('node:fs');
const path = require('node:path');
const lignes = (...l) => l.join('\n');
const correctifs = {
  'social.adapter.js': [
    [
      lignes(
        "this.agentFetch = (input, init) => this.fetch(typeof input === 'string'",
        '            ? input',
        '            : input instanceof URL',
        '                ? input.href',
        '                : input.url, init, this.identifier);',
      ),
      lignes(
        'this.agentFetch = async (input, init) => input instanceof Request',
        '            ? this.fetch(input.url, {',
        '                method: input.method,',
        '                headers: Object.fromEntries(input.headers),',
        '                ...(input.body ? { body: await input.arrayBuffer() } : {}),',
        '                signal: input.signal,',
        '                ...init,',
        '            }, this.identifier)',
        '            : this.fetch(input instanceof URL ? input.href : input, init, this.identifier);',
      ),
    ],
    [
      lignes(
        "this.logger.warn('Bluesky callback validation failed');",
        "            return 'Invalid credentials';",
      ),
      lignes(
        "this.logger.warn('Bluesky callback validation failed');",
        "            return 'Fill in the three fields. Service must be a full https URL, usually https://bsky.social';",
      ),
    ],
    [
      lignes(
        "this.logger.warn('Bluesky authentication failed');",
        "            return 'Invalid credentials';",
      ),
      // Seul le code d'erreur sort : l'exception porte le corps de la requete, donc le mot de passe.
      lignes(
        'const cause = e?.cause ?? e;',
        "            let code = '';",
        '            try { code = String(JSON.parse(cause.json).error); } catch { /* pas de reponse JSON */ }',
        "            if (cause?.status === 429) code = 'RateLimitExceeded';",
        "            if (!/^[A-Za-z]{1,60}$/.test(code)) code = '';",
        "            this.logger.warn(`Bluesky authentication failed: ${code || 'no usable answer'}`);",
        "            if (code === 'AuthFactorTokenRequired')",
        "                return 'Bluesky asks for an email code: use an App Password, not the account password';",
        "            if (code === 'AuthenticationRequired')",
        "                return 'Bluesky refused the identifier or password: use the full handle without @ and an App Password';",
        '            return code',
        '                ? `Bluesky refused the connection (${code})`',
        "                : 'No usable answer from the Service URL, usually https://bsky.social';",
      ),
    ],
  ],
  'integration.missing.scopes.js': [
    ['msg: exception.message,', 'msg: exception.message,\n            message: exception.message,'],
  ],
};
const args = process.argv.slice(2);
for (let i = 0; i < args.length; i += 2) {
  const [src, dst] = args.slice(i, i + 2);
  const nom = path.basename(src);
  let code = fs.readFileSync(src, 'utf8');
  const paires = correctifs[nom] ?? [];
  const trouve = paires.length > 0 && paires.every(([avant]) => code.split(avant).length === 2);
  if (trouve) for (const [avant, apres] of paires) code = code.replace(avant, () => apres);
  fs.writeFileSync(dst, code);
  console.log(`PATCH_BLUESKY=${trouve ? 'applique' : 'absent (copie sans changement)'} ${nom}`);
}
