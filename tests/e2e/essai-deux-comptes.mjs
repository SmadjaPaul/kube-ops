#!/usr/bin/env node
// Essai à deux comptes de test sur les routes MCP ouvertes au groupe `family` (PLT-1030/1031, suite de kube-ops#3409).
// À copier dans kube-ops/tests/e2e/ puis : node essai-deux-comptes.mjs [--only slug,slug] [--liste]
// Lecture seule côté cluster. Données synthétiques seulement, jamais celles de la famille.
// Jamais affiché : mots de passe, jetons, clés. Sortie : CHECK <id> PASS|FAIL|BLOCKED|NOT_TESTED, puis
// ESSAI_DEUX_COMPTES=PASS|FAIL|BLOCKED (code 0 / 1 / 2). Niveau de preuve si PASS : RUNTIME.
//
// Variables (voir protocole.md) :
//   E2E_USERNAME / E2E_PASSWORD, E2E_USER_B_USERNAME / E2E_USER_B_PASSWORD   les deux comptes de test (Doppler, doppler-safe.sh)
//   E2E_KEY_A_<SLUG> / E2E_KEY_B_<SLUG>   clé de chaque compte dans l'application (routes à clé collée), SLUG en majuscules
//   E2E_PROBE_<SLUG>   JSON {"tool":"suffixe","args":{}} qui remplace la sonde par défaut
//   MCP_BASE (https://mcp.smadja.dev), AUTHENTIK_URL (https://auth.smadja.dev)
// Objet témoin : dans chaque application, le compte A porte un objet nommé ESSAI-A-<slug>, le compte B ESSAI-B-<slug>.
import { chromium } from '@playwright/test';
import { createHash, randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';

const MCP = process.env.MCP_BASE ?? 'https://mcp.smadja.dev';
const AK = process.env.AUTHENTIK_URL ?? 'https://auth.smadja.dev';
const BLUEPRINT = process.env.BLUEPRINT ?? '../../k8s/infrastructure/auth/authentik/extra/blueprints/apps-mcp-gateway.yaml';
const UA = 'essai-deux-comptes/1';
const K = 'clé'; // route à clé collée (en-tête X-Cle-Personnelle ou X-Recettes-Key)
const M = 'commune'; // accès commun de la maison (Home Assistant) : pas d'isolation par personne, on teste la liste d'outils
const C = 'calculée'; // clé calculée par la passerelle depuis le sujet signé : aucune clé à fournir
// slug : [chemin MCP, client Authentik, mode, portées en plus, sonde par défaut {tool, args} ou null, en-tête de clé]
const ROUTES = {
  budget:       ['/budget/mcp', 'mcp-budget', K, [], { tool: 'listCategories', args: {} }],
  favoris:      ['/favoris/mcp', 'mcp-favoris', K, [], { tool: 'listBookmarks', args: {} }],
  tableaux:     ['/tableaux/mcp', 'mcp-tableaux', K, [], { tool: 'listOrgs', args: {} }],
  taches:       ['/taches/mcp', 'mcp-taches', K, [], { tool: 'listTasks', args: {} }],
  podcasts:     ['/podcasts/mcp', 'mcp-podcasts', K, [], { tool: 'listPodcasts', args: {} }],
  livres:       ['/livres/mcp', 'mcp-livres', K, [], { tool: 'searchBooks', args: { query: { q: 'ESSAI' } } }],
  jeux:         ['/jeux/mcp', 'mcp-jeux', K, [], { tool: 'listRoms', args: {} }],
  cuisine:      ['/cuisine/mcp', 'mcp-cuisine', K, ['cuisine'], { tool: 'searchRecipes', args: { query: { search: 'ESSAI' } } }],
  galerie:      ['/galerie/mcp', 'mcp-galerie', K, [], { tool: 'listAlbums', args: {} }],
  recettes:     ['/recettes/mcp', 'mcp-recettes', K, ['recettes'], { tool: 'listShoppingLists', args: {} }, 'x-recettes-key'],
  voyages:      ['/voyages/mcp', 'mcp-voyages', C, ['voyages'], { tool: 'list_trips', args: {} }],
  photos:       ['/photos/mcp', 'mcp-photos', C, ['photos'], { tool: 'listAlbums', args: {} }],
  'photos-albums': ['/photos/albums/mcp', 'mcp-photos-albums', C, ['photos_albums'], null],
  fichiers:     ['/fichiers/mcp', 'mcp-fichiers', C, ['fichiers'], { tool: 'list_fichiers', args: {} }],
  sante:        ['/sante/mcp', 'mcp-sante', C, ['sante'], null],
  modifier:     ['/modifier/mcp', 'mcp-modifier', C, ['modifier_documents', 'modifier_actualites'], null],
  'famille-demandes': ['/famille/demandes/mcp', 'mcp-famille-demandes', C, ['documents', 'recettes', 'actualites'], { tool: 'list_mes_applications', args: {} }],
  maison:       ['/maison-agent/mcp', 'mcp-maison-agent', M, [], null],
  // En attente de fusion : kube-ops#3427 (messagerie, brouillons) et #3428 (musique). Absents de config.yaml : BLOCKED.
  messagerie:   ['/messagerie/mcp', 'mcp-messagerie', K, [], { tool: 'listRooms', args: {} }],
  brouillons:   ['/brouillons/mcp', 'mcp-brouillons', K, [], { tool: 'listPosts', args: {} }],
  musique:      ['/musique/mcp', 'mcp-musique', K, [], { tool: 'getPlaylists', args: {} }],
};
// Routes réservées à un propriétaire : un compte `family` ne doit jamais obtenir de jeton (Home Assistant compris).
const OWNER_ONLY = ['mcp-maureen-agent', 'mcp-paul-agent', 'mcp-plateforme-rakazo', 'mcp-engineering'];
const DESTRUCTIVE = new Set(['delete', 'destroy', 'reset', 'purge', 'send', 'invite', 'share', 'pay', 'kick', 'ban', 'unlock', 'disarm', 'publish']);
const SENSIBLE = /(lock|alarm|camera|garage|siren|cover|play_media|webhook|shell|script__(?!maison_musique))/i;
const destructive = (n) => n.replace(/([a-z])([A-Z])/g, '$1_$2').toLowerCase().split('_').some((w) => DESTRUCTIVE.has(w));

// Refus d'une application amont rendu comme contenu par la passerelle (isError faux) : {"detail":"refused"}, 401, 403.
const REFUS = /"detail":\s*"(refused|unauthorized|forbidden)|clé absente|mal collée/i;
const out = [];
const res = (id, st, why = '') => { out.push([id, st]); console.log(`CHECK ${id} ${st}${why ? ' ' + why : ''}`); };
const arg = (n) => { const i = process.argv.indexOf(n); return i < 0 ? null : (process.argv[i + 1] ?? ''); };
const only = arg('--only')?.split(',').filter(Boolean);
const env = (n) => process.env[n];
const up = (s) => s.toUpperCase().replace(/-/g, '_');
const need = ['E2E_PASSWORD', 'E2E_USER_B_PASSWORD'].filter((n) => !env(n));
if (need.length) { console.log(`BLOCKED variables absentes : ${need.join(', ')}`); console.log('ESSAI_DEUX_COMPTES=BLOCKED'); process.exit(2); }
const ACCOUNTS = {
  A: { user: env('E2E_USERNAME') ?? 'test-userready', pass: env('E2E_PASSWORD') },
  B: { user: env('E2E_USER_B_USERNAME') ?? 'e2e-user-secondary', pass: env('E2E_USER_B_PASSWORD') },
};
if (process.argv.includes('--liste')) { for (const [s, r] of Object.entries(ROUTES)) console.log(s, r[0], r[2]); process.exit(0); }

// --- Redirection de chaque client, lue dans le blueprint (la préférence va au rappel de ai.smadja.dev) ---
const bp = readFileSync(BLUEPRINT, 'utf8').split('model: authentik_providers_oauth2.oauth2provider').slice(1);
const redirectOf = (client) => {
  const b = bp.find((x) => new RegExp(`client_id: ${client}\\b`).test(x));
  if (!b) return null;
  const urls = [...b.matchAll(/\{url: "([^"]+)"/g)].map((m) => m[1]);
  return urls.find((u) => u.startsWith('https://ai.smadja.dev/')) ?? urls[0] ?? null;
};

// --- OAuth : code d'autorisation capté par interception du rappel, PKCE S256, aucun serveur local ---
async function login(page, { user, pass }) {
  const id = page.locator('input[name="uid"], input[name="username"], ak-stage-identification input:not([type="hidden"])').first();
  await id.waitFor({ timeout: 20000 });
  await id.fill(user);
  await page.getByRole('button', { name: /continue|log in|sign in|next|se connecter|suivant|continuer/i }).first().click();
  const stage = page.locator('ak-stage-password');
  await stage.waitFor({ timeout: 20000 });
  await stage.locator('input[name="password"]').fill(pass);
  await stage.locator('button[type="submit"]').click();
}
async function getCode(browser, who, client, scopes) {
  const redirect = redirectOf(client);
  if (!redirect) return { blocked: `client ${client} absent du blueprint` };
  const verifier = randomBytes(32).toString('base64url');
  const challenge = createHash('sha256').update(verifier).digest('base64url');
  const state = randomBytes(8).toString('hex');
  const url = `${AK}/application/o/authorize/?` + new URLSearchParams({
    response_type: 'code', client_id: client, redirect_uri: redirect, scope: ['openid', 'offline_access', ...scopes].join(' '),
    state, code_challenge: challenge, code_challenge_method: 'S256' });
  const ctx = await browser.newContext({ userAgent: UA });
  const page = await ctx.newPage();
  let code = null;
  const cb = new URL(redirect);
  await page.route((u) => u.origin === cb.origin && u.pathname === cb.pathname, async (route) => {
    const u = new URL(route.request().url());
    if (u.searchParams.get('state') === state) code = u.searchParams.get('code');
    await route.abort();
  });
  try {
    await page.goto(url, { waitUntil: 'domcontentloaded' }).catch(() => {});
    await login(page, ACCOUNTS[who]);
    for (let i = 0; i < 8 && !code; i++) { // écran(s) de consentement : on accepte, jamais autre chose
      await page.waitForTimeout(1500);
      const b = page.getByRole('button', { name: /^(continue|allow|accept|authorize|continuer|autoriser)/i }).first();
      if (await b.count()) await b.click().catch(() => {});
    }
  } catch { /* refus ou écran inconnu : code reste nul */ }
  await ctx.close();
  return code ? { code, verifier, redirect } : { denied: true };
}
async function token(browser, who, client, scopes) {
  const g = await getCode(browser, who, client, scopes);
  if (!g.code) return g;
  const r = await fetch(`${AK}/application/o/token/`, { method: 'POST', headers: { 'content-type': 'application/x-www-form-urlencoded', 'user-agent': UA },
    body: new URLSearchParams({ grant_type: 'authorization_code', code: g.code, client_id: client, redirect_uri: g.redirect, code_verifier: g.verifier }) });
  const j = await r.json().catch(() => ({}));
  return j.access_token ? { token: j.access_token } : { blocked: `échange refusé (${r.status})` };
}

// --- MCP en HTTP (session ouverte à la demande pour les routes qui l exigent) ---
let rid = 0;
const sessions = new Map(); // route MCP à session (en-tête Mcp-Session-Id) : initialize une fois par chemin et jeton
async function post(path, tok, method, params, headers) {
  const r = await fetch(MCP + path, { method: 'POST', headers: { 'content-type': 'application/json', accept: 'application/json, text/event-stream',
    'user-agent': UA, ...(tok ? { authorization: `Bearer ${tok}` } : {}), ...headers }, body: JSON.stringify({ jsonrpc: '2.0', id: ++rid, method, params }) });
  return { r, txt: await r.text() };
}
async function rpc(path, tok, method, params, headers = {}) {
  const key = `${path}|${tok ?? ''}|${JSON.stringify(headers)}`;
  let { r, txt } = await post(path, tok, method, params, { ...headers, ...(sessions.has(key) ? { 'mcp-session-id': sessions.get(key) } : {}) });
  if (r.status === 400 && /session/i.test(txt) && method !== 'initialize') {
    const init = await post(path, tok, 'initialize', { protocolVersion: '2025-03-26', capabilities: {}, clientInfo: { name: 'essai-deux-comptes', version: '1' } }, headers);
    const sid = init.r.headers.get('mcp-session-id');
    if (sid) { sessions.set(key, sid); ({ r, txt } = await post(path, tok, method, params, { ...headers, 'mcp-session-id': sid })); }
  }
  let body = null;
  const data = txt.split('\n').filter((l) => l.startsWith('data:')).map((l) => l.slice(5).trim());
  try { body = JSON.parse(data.length ? data[data.length - 1] : txt); } catch { /* corps non JSON */ }
  const refused = r.status >= 400 || !!body?.error || body?.result?.isError === true;
  return { status: r.status, body, text: txt, refused };
}
const list = async (path, tok, h) => (await rpc(path, tok, 'tools/list', {}, h)).body?.result?.tools?.map((t) => t.name) ?? null;
const call = (path, tok, name, args, h) => rpc(path, tok, 'tools/call', { name, arguments: args }, h);

// --- Essai ---
const browser = await chromium.launch();
const toks = {};
const slugs = Object.keys(ROUTES).filter((s) => !only || only.includes(s));
for (const slug of slugs) {
  const [path, client, mode, scopes, defProbe, hdr = 'x-cle-personnelle'] = ROUTES[slug];
  const id = (c) => `${slug}.${c}`;
  const keyOf = (w) => (mode === K ? env(`E2E_KEY_${w}_${up(slug)}`) : undefined);
  const hOf = (w, v) => ({ ...(mode === K ? { [hdr]: v ?? keyOf(w) ?? '' } : {}) });
  const t = {};
  for (const w of ['A', 'B']) {
    toks[`${w}:${client}`] ??= await token(browser, w, client, scopes);
    t[w] = toks[`${w}:${client}`];
  }
  if (!t.A.token || !t.B.token) {
    res(id('jeton'), t.A.denied || t.B.denied ? 'FAIL' : 'BLOCKED', t.A.blocked ?? t.B.blocked ?? 'refusé par Authentik : le groupe family doit pouvoir autoriser cette route');
    continue;
  }
  res(id('jeton'), 'PASS');
  const noTok = await rpc(path, null, 'tools/list', {});
  res(id('sans-jeton'), noTok.status === 401 || noTok.status === 403 ? 'PASS' : 'FAIL', `HTTP ${noTok.status}`);
  const lr = await rpc(path, t.A.token, 'tools/list', {}, hOf('A', mode === K ? (keyOf('A') ?? 'a'.repeat(64)) : undefined));
  const names = lr.body?.result?.tools?.map((x) => x.name) ?? null;
  if (!names) {
    const why = (lr.body?.error?.message ?? lr.text ?? '').replace(/\s+/g, ' ').slice(0, 160);
    res(id('outils'), 'BLOCKED', `tools/list illisible : HTTP ${lr.status} ${why}`);
    continue;
  }
  const bad = names.filter(destructive);
  res(id('outils-sans-geste-irreversible'), bad.length ? 'FAIL' : 'PASS', bad.join(','));
  if (mode === M) {
    const nb = await list(path, t.B.token, {});
    res(id('memes-outils-a-et-b'), JSON.stringify([...names].sort()) === JSON.stringify([...(nb ?? [])].sort()) ? 'PASS' : 'FAIL');
    const sens = names.filter((n) => SENSIBLE.test(n));
    res(id('aucun-outil-sensible'), sens.length ? 'FAIL' : 'PASS', sens.join(','));
    const live = names.find((n) => n.endsWith('GetLiveContext'));
    if (live) {
      const r = await call(path, t.A.token, live, {}, {});
      const hit = (r.text.match(/(lock|alarm_control_panel|camera)\./gi) ?? []).length;
      res(id('entites-sensibles-non-exposees'), r.refused ? 'BLOCKED' : hit ? 'FAIL' : 'PASS', r.refused ? 'GetLiveContext refusé' : `${hit} entité(s) lock/alarm/camera`);
    }
    res(id('isolation'), 'NOT_TESTED', 'accès commun voulu par po (29/12) : pas d\'isolation par personne');
    continue;
  }
  const ghost = await call(path, t.A.token, `${slug}_delete`, {}, hOf('A'));
  res(id('operation-absente-refusee'), ghost.refused ? 'PASS' : 'FAIL');
  // Jeton d'une autre route refusé (audience).
  const other = slugs.find((s) => s !== slug && toks[`A:${ROUTES[s][1]}`]?.token);
  if (other) {
    const x = await rpc(path, toks[`A:${ROUTES[other][1]}`].token, 'tools/list', {});
    res(id('jeton-autre-route-refuse'), x.status === 401 || x.status === 403 || !!x.body?.error ? 'PASS' : 'FAIL', `jeton de ${other}, HTTP ${x.status}`);
  }
  // Sonde par défaut, remplaçable.
  const probe = env(`E2E_PROBE_${up(slug)}`) ? JSON.parse(env(`E2E_PROBE_${up(slug)}`)) : defProbe;
  if (mode === K && (!keyOf('A') || !keyOf('B'))) { res(id('isolation'), 'BLOCKED', `clés E2E_KEY_A_${up(slug)} / E2E_KEY_B_${up(slug)} absentes`); continue; }
  if (!probe) { res(id('isolation'), 'NOT_TESTED', `pas de sonde : fournir E2E_PROBE_${up(slug)}`); continue; }
  const tool = names.find((n) => n.endsWith(probe.tool));
  if (!tool) { res(id('isolation'), 'BLOCKED', `outil ${probe.tool} absent de tools/list (outils : ${names.filter((n) => /list|search|get/i.test(n)).slice(0, 12).join(",")})`); continue; }
  if (mode === K) {
    const g = await call(path, t.A.token, tool, probe.args, hOf('A', 'pas-une-cle'));
    res(id('garde-format-cle'), g.refused || REFUS.test(g.text) ? 'PASS' : 'FAIL');
    const n = await call(path, t.A.token, tool, probe.args, {});
    res(id('sans-cle-refuse'), n.refused || REFUS.test(n.text) ? 'PASS' : 'FAIL');
  }
  const a = await call(path, t.A.token, tool, probe.args, hOf('A'));
  const b = await call(path, t.B.token, tool, probe.args, hOf('B'));
  const sa = `ESSAI-A-${slug}`, sb = `ESSAI-B-${slug}`;
  if (a.refused || b.refused) { res(id('isolation'), 'BLOCKED', `sonde refusée (A ${a.status}, B ${b.status}) : corriger E2E_PROBE_${up(slug)}`); continue; }
  const seesOwn = a.text.includes(sa) && b.text.includes(sb);
  const leak = a.text.includes(sb) || b.text.includes(sa);
  res(id('isolation-voit-le-sien'), seesOwn ? 'PASS' : 'BLOCKED', seesOwn ? '' : 'objet témoin absent : le créer dans chaque compte');
  res(id('isolation-ne-voit-pas-lautre'), leak ? 'FAIL' : seesOwn ? 'PASS' : 'NOT_TESTED');
}
// Routes réservées : aucun compte family ne doit y obtenir de jeton.
for (const client of OWNER_ONLY) {
  if (only && !only.includes('proprietaire')) break;
  const g = await getCode(browser, 'A', client, []);
  res(`reservee.${client}`, g.code ? 'FAIL' : g.blocked ? 'BLOCKED' : 'PASS', g.code ? 'un compte family a obtenu un code' : g.blocked ?? '');
}
await browser.close();
const fail = out.filter(([, s]) => s === 'FAIL').length, blocked = out.filter(([, s]) => s === 'BLOCKED').length;
const verdict = fail ? 'FAIL' : blocked ? 'BLOCKED' : 'PASS';
console.log(`ESSAI_DEUX_COMPTES=${verdict} (${out.length} contrôles, ${fail} FAIL, ${blocked} BLOCKED)`);
process.exit(verdict === 'PASS' ? 0 : verdict === 'FAIL' ? 1 : 2);
