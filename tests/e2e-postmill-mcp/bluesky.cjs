// Vrai adaptateur Bluesky de l'image, serveur Bluesky simule en memoire : meme exigence que le vrai
// (profil refuse sans Authorization). Usage : node bluesky.cjs <connecte|echec>
require('/app/apps/backend/dist/apps/backend/src/register-provider-paths.js'); // comme main.js
const { BlueskyProvider } = require('/app/apps/backend/dist/libraries/providers/bluesky/src/v1/social.adapter.js');
const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const json = (status, o) => new Response(JSON.stringify(o), { status, headers: { 'content-type': 'application/json' } });
(async () => {
  const p = new BlueskyProvider();
  p.fetch = async (url, init = {}) => {
    const auth = new Headers(init.headers).get('authorization');
    const path = new URL(url).pathname;
    console.log('  recu', init.method || 'GET', path, 'autorisation:', auth ? 'oui' : 'NON');
    if (path.endsWith('createSession')) return json(200, { accessJwt: 'a.b.c', refreshJwt: 'a.b.c', handle: 'banc.test', did, active: true });
    if (auth !== 'Bearer a.b.c') return json(401, { error: 'AuthMissing', message: 'Authentication Required' });
    // Envoi d'un fichier : le corps et la methode doivent arriver intacts.
    if (path.endsWith('uploadBlob')) return json(200, { blob: { taille: Buffer.from(init.body).length, methode: init.method } });
    return json(200, { did, handle: 'banc.test' });
  };
  const code = Buffer.from(JSON.stringify({ service: 'https://bsky.example', identifier: 'banc.test', password: 'mot-de-passe' })).toString('base64');
  const r = await p.authenticate({ code, codeVerifier: 'none' }, undefined);
  const obtenu = r && r.id === did ? 'connecte' : 'echec';
  let ok = obtenu === process.argv[2];
  if (obtenu === 'connecte') {
    const q = new Request('https://bsky.example/xrpc/com.atproto.repo.uploadBlob', { method: 'POST', body: 'abcde', headers: { authorization: 'Bearer a.b.c' } });
    const { blob } = await (await p.agentFetch(q)).json();
    console.log('  fichier', JSON.stringify(blob));
    ok = ok && blob.taille === 5 && blob.methode === 'POST';
  }
  console.log(`BLUESKY attendu=${process.argv[2]} obtenu=${obtenu} ${ok ? 'PASS' : 'FAIL'}`);
  process.exit(ok ? 0 : 1);
})().catch((e) => { console.error(e); process.exit(1); });
