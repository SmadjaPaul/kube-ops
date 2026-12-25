// Banc images.sh : joue dans le conteneur Postmill, qui n'a pas de port publie (reseau sans Internet).
const crypto = require('node:crypto');
const fs = require('node:fs');
const base = 'http://127.0.0.1:3000';
const headers = { 'content-type': 'application/json', origin: 'https://postmill.example.test' };
const state = () => JSON.parse(fs.readFileSync('/banc/client.json', 'utf8'));
const call = (path, init = {}) => fetch(base + path, { ...init, headers: { ...headers, ...init.headers },
  signal: AbortSignal.timeout(120000) });
const rpc = async (key, method, params, session) => {
  const r = await call('/mcp', { method: 'POST', body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }),
    headers: { accept: 'application/json, text/event-stream', authorization: `Bearer ${key}`,
      'mcp-protocol-version': '2025-06-18', ...(session && { 'mcp-session-id': session }) } });
  const text = await r.text();
  const line = [text, ...text.split('\n').filter((l) => l.startsWith('data:')).map((l) => l.slice(5))]
    .map((l) => { try { return JSON.parse(l); } catch { return null; } }).filter(Boolean).pop();
  return { session: r.headers.get('mcp-session-id'), data: line, text };
};
const mcp = async (name, args) => {
  const { key } = state();
  const { session } = await rpc(key, 'initialize',
    { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'banc', version: '1' } });
  const { data, text } = await rpc(key, 'tools/call', { name, arguments: args }, session);
  const result = data?.result;
  const out = result?.structuredContent ?? result?.content?.[0]?.text ?? text;
  console.log(typeof out === 'string' ? out : JSON.stringify(out));
  // Un echec d'outil Postmill peut revenir sans isError : la forme attendue fait foi.
  if (!result || result.isError || /"error"\s*:\s*true|No default configured/.test(JSON.stringify(result))) process.exit(1);
};

const actions = {
  health: async () => { if (!(await call('/health/live')).ok) process.exit(1); },
  register: async () => {
    const r = await call('/auth/register', { method: 'POST', body: JSON.stringify({ provider: 'LOCAL',
      email: 'banc@example.com', password: `${crypto.randomBytes(16).toString('hex')}Aa1!`, company: 'banc', name: 'banc' }) });
    const jwt = /auth=([^;]*)/.exec(r.headers.get('set-cookie') || '')?.[1];
    const k = await (await call('/user/api-keys', { method: 'POST', headers: { auth: jwt }, body: '{"name":"banc"}' })).json();
    if (!jwt || !k.plaintext) process.exit(1);
    fs.writeFileSync('/banc/client.json', JSON.stringify({ jwt, key: k.plaintext }));
  },
  mcp: () => mcp(process.argv[3], JSON.parse(process.argv[4])),
  text: () => mcp('generatePostContent', { prompt: 'bonjour', reasoning: 'high' }),
  // Le fichier range (servi par nginx depuis /uploads en production) porte les octets d'une image.
  fetch: async () => {
    const path = new URL(process.argv[3], base).pathname.replace(/^\/api/, '');
    const bytes = fs.readFileSync(path.startsWith('/uploads/') ? path : `/uploads${path}`);
    if (!(bytes[0] === 0xff || bytes[0] === 0x89 || bytes.subarray(0, 4).toString() === 'RIFF')) process.exit(1);
  },
  editor: async () => {
    const r = await call('/media/generate-image', { method: 'POST', headers: { auth: state().jwt }, body: '{"prompt":"un phare"}' });
    const body = await r.json();
    if (!r.ok || !String(body.output).startsWith('data:image/')) { console.log(r.status, JSON.stringify(body).slice(0, 300)); process.exit(1); }
  },
  // Temoin du releve : la meme cle envoyee a une autre destination doit etre vue.
  leak: async () => { await fetch('https://api.openai.com/v1/models', { headers: { authorization: `Bearer ${process.argv[3]}` } }); },
};
actions[process.argv[2]]().catch((e) => { console.log(e.message); process.exit(1); });
