// Vrai adaptateur Bluesky et vrai filtre d'erreur de l'image, serveur Bluesky simule en memoire : meme
// exigence que le vrai (profil refuse sans Authorization). Usage : node bluesky.cjs <origine|corrige>
const dist = '/app/apps/backend/dist';
require(`${dist}/apps/backend/src/register-provider-paths.js`); // comme main.js
const { BlueskyProvider } = require(`${dist}/libraries/providers/bluesky/src/v1/social.adapter.js`);
const { NotEnoughScopesFilter } = require(`${dist}/libraries/nestjs-libraries/src/integrations/integration.missing.scopes.js`);
const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const secret = 'mot-de-passe-factice';
const json = (status, o) => new Response(JSON.stringify(o), { status, headers: { 'content-type': 'application/json' } });
const corrige = process.argv[2] === 'corrige';

async function essai(refus, service = 'https://bsky.example') {
  const p = new BlueskyProvider();
  p.fetch = async (url, init = {}) => {
    const auth = new Headers(init.headers).get('authorization');
    const path = new URL(url).pathname;
    // Comme SocialAbstract.fetch : un refus est une exception qui porte la reponse ET la requete.
    if (refus) throw Object.assign(new Error('refus'), { json: refus, body: init.body && Buffer.from(init.body).toString() });
    if (path.endsWith('createSession')) return json(200, { accessJwt: 'a.b.c', refreshJwt: 'a.b.c', handle: 'banc.test', did, active: true });
    if (auth !== 'Bearer a.b.c') throw Object.assign(new Error('401'), { json: '{"error":"AuthMissing"}' });
    // Envoi d'un fichier : le corps et la methode doivent arriver intacts.
    if (path.endsWith('uploadBlob')) return json(200, { blob: { taille: Buffer.from(init.body).length, methode: init.method } });
    return json(200, { did, handle: 'banc.test' });
  };
  const code = Buffer.from(JSON.stringify({ service, identifier: 'banc.test', password: secret })).toString('base64');
  return [p, await p.authenticate({ code, codeVerifier: 'none' }, undefined)];
}

(async () => {
  let ok = true;
  const voir = (nom, vrai, detail = '') => { console.log(`BLUESKY ${nom} ${vrai ? 'PASS' : 'FAIL'} ${detail}`); ok &&= vrai; };
  const [p, r] = await essai();
  if (!corrige) {
    voir('origine-echec', r === 'Invalid credentials', String(r));
  } else {
    voir('connexion', r?.id === did);
    const q = new Request('https://bsky.example/xrpc/com.atproto.repo.uploadBlob', { method: 'POST', body: 'abcde', headers: { authorization: 'Bearer a.b.c' } });
    const { blob } = await (await p.agentFetch(q)).json();
    voir('fichier', blob.taille === 5 && blob.methode === 'POST', JSON.stringify(blob));
    for (const [nom, attendu, refus, service] of [
      ['refus', /identifier or password/, '{"error":"AuthenticationRequired"}'],
      ['double-facteur', /App Password/, '{"error":"AuthFactorTokenRequired"}'],
      ['autre-code', /\(AccountTakedown\)$/, '{"error":"AccountTakedown"}'],
      ['sans-reponse', /No usable answer/, '<html>'],
      ['code-hostile', /^No usable answer/, '{"error":"voir https://faux.example"}'],
      ['code-deux-lignes', /^No usable answer/, '{"error":"Faux\\nligne"}'],
      ['sans-https', /full https URL/, undefined, 'bsky.social'],
    ]) {
      const [, motif] = await essai(refus, service);
      voir(nom, typeof motif === 'string' && attendu.test(motif) && !motif.includes(secret), String(motif));
    }
  }
  // Reponse HTTP d'un refus : le formulaire des reglages lit `message`.
  let corps;
  const response = { status: () => ({ json: (o) => { corps = o; } }) };
  new NotEnoughScopesFilter().catch({ message: 'motif', expected: true }, { switchToHttp: () => ({ getResponse: () => response }) });
  voir('message', corrige ? corps.message === 'motif' && corps.msg === 'motif' : corps.message === undefined, JSON.stringify(corps));
  process.exit(ok ? 0 : 1);
})().catch((e) => { console.error(e.name, e.message); process.exit(1); });
