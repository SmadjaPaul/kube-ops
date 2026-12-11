#!/usr/bin/env node
// PLT-805: measure SilverBullet's own HTTP search endpoint on disposable synthetic data.
import { spawn, execFileSync } from 'node:child_process';
import { mkdtemp, rm, cp } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import net from 'node:net';

export function corpusPage(index, size) {
  if (index >= size) throw new RangeError('index exceeds corpus');
  const lang = index % 2 === 0 ? 'fr' : 'en';
  const localIndex = Math.floor(index / 2);
  const id = String(localIndex).padStart(4, '0');
  const phrase = lang === 'fr' ? 'nébuleuse orange' : 'copper meadow';
  const alt = lang === 'fr' ? 'orange loin nébuleuse' : 'meadow beyond copper';
  let text = `${lang.toUpperCase()} archive note ${id}.`;
  if (localIndex < 10) text += ` ${phrase} target ${lang} document ${id}.`;
  else if (localIndex < 20) text += ` ${alt} decoy ${lang} document ${id}.`;
  return { page: `bench/${lang}-${id}.md`, text };
}

export function relevance(items, expected) {
  const pages = [...new Set(items.map(item => String(item.page).replace(/\.md$/, '')))];
  const relevant = pages.filter(page => expected.has(page)).length;
  return { hits: pages.length, relevant, precision: pages.length ? relevant / pages.length : 0, recall: relevant / expected.size };
}

const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
const fail = message => { throw new Error(message); };
async function freePort() {
  const server = net.createServer();
  await new Promise((resolve, reject) => server.listen(0, '127.0.0.1', resolve).once('error', reject));
  const port = server.address().port;
  await new Promise(resolve => server.close(resolve));
  return port;
}
function cookieFrom(response) {
  const cookies = response.headers.getSetCookie?.() ?? [response.headers.get('set-cookie') ?? ''];
  const session = cookies.map(value => value.split(';', 1)[0]).find(value => /^auth_[^=]+=/.test(value));
  if (!session) fail(`login did not set a session cookie (HTTP ${response.status})`);
  return session;
}
function expectedPages(lang, count) {
  return new Set(Array.from({ length: count }, (_, n) => `bench/${lang}-${String(n).padStart(4, '0')}`));
}

async function corpusHash(base, cookie, size) {
  const hash = createHash('sha256');
  const concurrency = 20;
  for (let start = 0; start < size; start += concurrency) {
    const batch = await Promise.all(Array.from({ length: Math.min(concurrency, size - start) }, async (_, offset) => {
      const { page } = corpusPage(start + offset, size);
      const route = page.split('/').map(encodeURIComponent).join('/');
      const response = await fetch(`${base}/.fs/${route}`, { headers: { cookie } });
      if (!response.ok) fail(`fixture read failed: ${response.status} ${page}`);
      return { page, text: await response.text() };
    }));
    for (const { page, text } of batch) {
      hash.update(page);
      hash.update('\0');
      hash.update(text);
      hash.update('\0');
    }
  }
  return hash.digest('hex');
}

async function stopServer(child) {
  if (!child || child.exitCode !== null) return;
  child.kill('SIGTERM');
  const stopped = await Promise.race([
    new Promise(resolve => child.once('exit', () => resolve(true))),
    sleep(3000).then(() => false),
  ]);
  if (!stopped) fail('SilverBullet did not stop cleanly before snapshot');
}

async function main() {
  const args = process.argv.slice(2);
  const binaryIndex = args.indexOf('--binary');
  const binary = binaryIndex >= 0 ? args[binaryIndex + 1] : '';
  if (!binary) fail('usage: node scripts/silverbullet-search-bench.mjs --binary /path/to/silverbullet-3.0.1');
  const version = execFileSync(binary, ['--version'], { encoding: 'utf8' }).trim();
  if (!/^silverbullet 3\.0\.1-0-g1a4e3ad6-/.test(version)) fail(`expected the official SilverBullet 3.0.1 build; got ${version}`);

  const work = await mkdtemp(path.join(tmpdir(), 'plt805-sb-search-'));
  const data = path.join(work, 'data');
  const logs = await import('node:fs/promises').then(fs => fs.open(path.join(work, 'server.log'), 'w'));
  const password = `bench-${crypto.randomUUID()}-only`;
  let server;
  try {
    execFileSync(binary, ['setup', '--admin', `benchmark:${password}`, '--space', 'bench', '--at', '/', data], { stdio: 'ignore' });
    const port = await freePort();
    server = spawn(binary, [data], {
      env: { PATH: process.env.PATH ?? '/usr/bin:/bin', HOME: work, TMPDIR: work,
        SB_HOSTNAME: '127.0.0.1', SB_PORT: String(port), SB_SHELL_BACKEND: 'off', SB_UPDATE_CHECK: '0' },
      stdio: ['ignore', logs.fd, logs.fd],
    });
    const base = `http://127.0.0.1:${port}`;
    let ready = false;
    for (let attempt = 0; attempt < 120; attempt++) {
      if (server.exitCode !== null) fail(`SilverBullet exited (${server.exitCode}); see temporary server log`);
      try { if ((await fetch(`${base}/.instance`)).ok) { ready = true; break; } } catch {}
      await sleep(250);
    }
    if (!ready) fail('SilverBullet did not become ready within 30 seconds');
    const login = await fetch(`${base}/.auth`, {
      method: 'POST', headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ username: 'benchmark', password, sharedComputer: 'true' }), redirect: 'manual',
    });
    if (!login.ok) fail(`synthetic account login failed (HTTP ${login.status})`);
    const cookie = cookieFrom(login);
    const headers = { cookie, 'content-type': 'text/markdown', 'x-sync-mode': 'true' };

    for (const size of [100, 1000]) {
      const seedStart = performance.now();
      for (let index = 0; index < size; index++) {
        const { page, text } = corpusPage(index, size);
        const route = page.split('/').map(encodeURIComponent).join('/');
        const response = await fetch(`${base}/.fs/${route}`, { method: 'PUT', headers, body: text });
        if (!response.ok) fail(`fixture write failed: ${response.status} ${page}`);
      }
      const seedSeconds = Number(((performance.now() - seedStart) / 1000).toFixed(2));
      const status = await fetch(`${base}/.search/status`, { headers: { cookie } }).then(r => r.json());
      if (!status.ready || !status.capabilities?.modes?.includes('phrase')) fail(`native search not ready: ${JSON.stringify(status)}`);
      const measurements = [];
      for (const [lang, query, mode, expectedCount] of [
        ['fr', 'nébuleuse orange', 'words', 20], ['fr', 'nébuleuse orange', 'phrase', 10],
        ['en', 'copper meadow', 'words', 20], ['en', 'copper meadow', 'phrase', 10],
      ]) {
        const samples = [];
        let last;
        for (let n = 0; n < 16; n++) {
          const started = performance.now();
          const response = await fetch(`${base}/.search/query`, {
            method: 'POST', headers: { cookie, 'content-type': 'application/json', 'x-await-index': '1' },
            body: JSON.stringify({ query, mode, scope: 'pages', limit: 50 }),
          });
          if (!response.ok) fail(`native search failed: HTTP ${response.status}`);
          last = await response.json();
          samples.push(performance.now() - started);
        }
        const sorted = samples.slice(1).sort((a, b) => a - b); // discard one warm-up
        const expected = expectedPages(lang, mode === 'phrase' ? 10 : expectedCount);
        const score = relevance(last.items ?? [], expected);
        measurements.push({ lang, mode, total: last.total, ...score,
          p50_ms: Math.round(sorted[Math.floor((sorted.length - 1) * 0.50)]),
          p95_ms: Math.round(sorted[Math.ceil(sorted.length * 0.95) - 1]) });
      }
      const rssKb = Number(execFileSync('ps', ['-o', 'rss=', '-p', String(server.pid)], { encoding: 'utf8' }).trim());
      process.stdout.write(JSON.stringify({ version, corpus_notes: size, fixture_pages: size, seed_seconds: seedSeconds, server_rss_mib: Number((rssKb / 1024).toFixed(1)), measurements }) + '\n');
      if (measurements.some(item => item.hits !== (item.mode === 'phrase' ? 10 : 20) || item.recall !== 1)) fail(`unexpected relevance/count at corpus size ${size}`);
    }

    const beforeHash = await corpusHash(base, cookie, 1000);
    await stopServer(server);
    server = undefined;
    const restoredData = path.join(work, 'restored-data');
    await cp(data, restoredData, { recursive: true, errorOnExist: true });
    const restoredPort = await freePort();
    server = spawn(binary, [restoredData], {
      env: { PATH: process.env.PATH ?? '/usr/bin:/bin', HOME: work, TMPDIR: work,
        SB_HOSTNAME: '127.0.0.1', SB_PORT: String(restoredPort), SB_SHELL_BACKEND: 'off', SB_UPDATE_CHECK: '0' },
      stdio: ['ignore', logs.fd, logs.fd],
    });
    const restoredBase = `http://127.0.0.1:${restoredPort}`;
    let restoredReady = false;
    for (let attempt = 0; attempt < 120; attempt++) {
      if (server.exitCode !== null) fail(`restored SilverBullet exited (${server.exitCode}); see temporary server log`);
      try { if ((await fetch(`${restoredBase}/.instance`)).ok) { restoredReady = true; break; } } catch {}
      await sleep(250);
    }
    if (!restoredReady) fail('restored SilverBullet did not become ready within 30 seconds');
    const restoredLogin = await fetch(`${restoredBase}/.auth`, {
      method: 'POST', headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ username: 'benchmark', password, sharedComputer: 'true' }), redirect: 'manual',
    });
    if (!restoredLogin.ok) fail(`restored synthetic account login failed (HTTP ${restoredLogin.status})`);
    const restoredCookie = cookieFrom(restoredLogin);
    const afterHash = await corpusHash(restoredBase, restoredCookie, 1000);
    if (afterHash !== beforeHash) fail(`restored corpus hash differs: before=${beforeHash} after=${afterHash}`);
    const restoredSearchResponse = await fetch(`${restoredBase}/.search/query`, {
      method: 'POST', headers: { cookie: restoredCookie, 'content-type': 'application/json', 'x-await-index': '1' },
      body: JSON.stringify({ query: 'nébuleuse orange', mode: 'phrase', scope: 'pages', limit: 50 }),
    });
    if (!restoredSearchResponse.ok) fail(`restored native search failed: HTTP ${restoredSearchResponse.status}`);
    const restoredSearch = await restoredSearchResponse.json();
    const restoredScore = relevance(restoredSearch.items ?? [], expectedPages('fr', 10));
    if (restoredScore.hits !== 10 || restoredScore.recall !== 1) fail('restored native search returned unexpected results');
    process.stdout.write(JSON.stringify({ restore: 'PASS', fixture_pages: 1000, sha256: afterHash }) + '\n');
  } finally {
    if (server && server.exitCode === null) {
      server.kill('SIGTERM');
      await Promise.race([new Promise(resolve => server.once('exit', resolve)), sleep(3000)]);
    }
    await logs.close();
    await rm(work, { recursive: true, force: true });
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  main().catch(error => { console.error(`SILVERBULLET_SEARCH_BENCH=FAIL ${error.message}`); process.exitCode = 1; });
}
