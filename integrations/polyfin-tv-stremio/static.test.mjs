import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

const file = async path => JSON.parse(await readFile(new URL(path, import.meta.url), 'utf8'));
const HOSTS = ['live.france24.com', 'cdn-euronews.akamaized.net', 'artesimulcast.akamaized.net', 'live-kto.akamaized.net'];

test('manifest declares one Stremio tv catalog and no guide', async () => {
  const m = await file('./static/manifest.json');
  assert.equal(m.id, 'dev.smadja.tv');
  assert.deepEqual(m.resources, ['catalog', 'meta', 'stream']);
  assert.deepEqual(m.types, ['tv']);
  assert.deepEqual(m.catalogs, [{ type: 'tv', id: 'chaines', name: 'Télé en direct' }]);
  assert.deepEqual(m.idPrefixes, ['smadjatv-']);
  assert.ok(!m.catalogs.some(c => (c.extra ?? []).some(e => e.name === 'date')), 'no native EPG without a verified source');
});

test('each channel has meta and one direct HTTPS HLS stream on an allowed host', async () => {
  const { metas } = await file('./static/catalog/tv/chaines.json');
  assert.equal(metas.length, 8);
  assert.equal(new Set(metas.map(x => x.id)).size, 8);
  for (const c of metas) {
    assert.equal(c.type, 'tv');
    assert.match(c.id, /^smadjatv-[a-z0-9-]+$/);
    const { meta } = await file(`./static/meta/tv/${c.id}.json`);
    assert.equal(meta.id, c.id);
    assert.equal(meta.name, c.name);
    const { streams } = await file(`./static/stream/tv/${c.id}.json`);
    assert.equal(streams.length, 1);
    const url = new URL(streams[0].url);
    assert.equal(url.protocol, 'https:');
    assert.ok(HOSTS.includes(url.hostname), url.hostname);
    assert.match(url.pathname, /\.m3u8$/);
    assert.equal(url.search, '', 'no token or query in an address');
  }
});

test('only French and English channels', async () => {
  const { metas } = await file('./static/catalog/tv/chaines.json');
  for (const c of metas) {
    const { meta } = await file(`./static/meta/tv/${c.id}.json`);
    assert.ok(['fr', 'en'].includes(meta.language));
  }
});
