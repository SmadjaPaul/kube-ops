import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

const file = async path => JSON.parse(await readFile(new URL(path, import.meta.url), 'utf8'));
const expected = ['fip', 'fip-cultes', 'fip-sacre-francais', 'fip-groove', 'fip-rock', 'fip-jazz', 'fip-reggae', 'fip-pop', 'fip-electro', 'fip-monde', 'fip-nouveautes', 'fip-hip-hop', 'fip-metal', 'france-inter', 'france-info', 'france-musique', 'mouv'];

test('static Eclipse manifest needs only catalog and creates no extra My music library', async () => {
  const m = await file('./static/manifest.json');
  assert.equal(m.contentType, 'music');
  assert.deepEqual(m.resources, ['catalog']);
  assert.deepEqual(m.catalogs.map(c => c.id), ['stations', 'pop-rock-electro', 'jazz-monde-classique', 'info-culture']);
  assert.ok(m.catalogs.every(c => c.type === 'track' && c.name));
  assert.equal(m.id, 'dev.smadja.radio-france');
  assert.equal(m.version, '0.3.0');
  assert.ok(m.name);
});

test('all 13 FIP feeds and 4 other Radio France stations use direct HTTPS MP3', async () => {
  const catalog = await file('./static/catalog/stations');
  assert.deepEqual(catalog.items.map(t => t.id), expected);
  assert.equal(new Set(catalog.items.map(x => x.id)).size, 17);
  assert.equal(catalog.items.filter(t => t.id.startsWith('fip')).length, 13);
  for (const t of catalog.items) {
    assert.equal(t.type, 'track');
    assert.equal(t.format, 'mp3');
    assert.equal(t.artist, 'Radio France');
    assert.equal(t.album, 'Radios en direct');
    const url = new URL(t.streamURL);
    assert.equal(url.protocol, 'https:');
    assert.equal(url.hostname, 'icecast.radiofrance.fr');
    assert.match(url.pathname, /^\/[a-z0-9-]+\.mp3$/);
    assert.equal(url.searchParams.get('id'), 'openapi');
    assert.equal(t.duration, undefined);
    assert.equal(t.isrc, undefined);
  }
});

test('each station has a self-hosted valid PNG thumbnail, not a third-party image hotlink', async () => {
  const catalog = await file('./static/catalog/stations');
  for (const t of catalog.items) {
    const imageUrl = new URL(t.artworkURL);
    assert.equal(imageUrl.origin, 'https://raw.githubusercontent.com');
    assert.equal(imageUrl.pathname, `/SmadjaPaul/kube-ops/main/integrations/polyfin-radio-eclipse/static/artwork/${t.id}.png`);
    const data = await readFile(new URL(`./static/artwork/${t.id}.png`, import.meta.url));
    assert.ok(data.subarray(0, 8).equals(Buffer.from([137,80,78,71,13,10,26,10])));
    assert.equal(data.readUInt32BE(16), 192);
    assert.equal(data.readUInt32BE(20), 192);
    assert.ok(data.length > 1000 && data.length < 100_000);
  }
});

test('the static payload has no server endpoints, cookies, credentials or code', async () => {
  const manifest = await file('./static/manifest.json');
  const catalog = await file('./static/catalog/stations');
  assert.doesNotMatch(JSON.stringify([manifest,catalog]), /torbox|authorization|cookie|accessKey|secretKey|API_KEY/i);
  assert.equal(manifest.resources.includes('search'), false);
  assert.equal(manifest.resources.includes('stream'), false);
  assert.ok(catalog.items.every(x=>typeof x.streamURL === 'string'));
});

test('genre rows list only stations of the full catalog, each station once overall', async () => {
  const all = (await file('./static/catalog/stations')).items;
  const byId = new Map(all.map(t => [t.id, t]));
  const seen = [];
  for (const id of ['pop-rock-electro', 'jazz-monde-classique', 'info-culture']) {
    const row = (await file(`./static/catalog/${id}`)).items;
    assert.ok(row.length > 0);
    for (const t of row) { assert.deepEqual(t, byId.get(t.id)); seen.push(t.id); }
  }
  assert.deepEqual([...seen].sort(), [...byId.keys()].sort());
});

// Live TV addon (integrations/polyfin-tv-stremio): checked here because this file is already played in CI.
const TV_HOSTS = ['live.france24.com', 'cdn-euronews.akamaized.net', 'artesimulcast.akamaized.net', 'live-kto.akamaized.net'];

test('TV addon: manifest declares one Stremio tv catalog and no guide', async () => {
  const m = await file('../polyfin-tv-stremio/static/manifest.json');
  assert.equal(m.id, 'dev.smadja.tv');
  assert.deepEqual(m.resources, ['catalog', 'meta', 'stream']);
  assert.deepEqual(m.types, ['tv']);
  assert.deepEqual(m.catalogs, [{ type: 'tv', id: 'chaines', name: 'Télé en direct' }]);
  assert.deepEqual(m.idPrefixes, ['smadjatv-']);
  assert.ok(!m.catalogs.some(c => (c.extra ?? []).some(e => e.name === 'date')), 'no native EPG without a verified source');
});

test('TV addon: each channel has meta and one direct HTTPS HLS stream on an allowed host', async () => {
  const { metas } = await file('../polyfin-tv-stremio/static/catalog/tv/chaines.json');
  assert.equal(metas.length, 8);
  assert.equal(new Set(metas.map(x => x.id)).size, 8);
  for (const c of metas) {
    assert.equal(c.type, 'tv');
    assert.match(c.id, /^smadjatv-[a-z0-9-]+$/);
    const { meta } = await file(`../polyfin-tv-stremio/static/meta/tv/${c.id}.json`);
    assert.equal(meta.id, c.id);
    assert.equal(meta.name, c.name);
    const { streams } = await file(`../polyfin-tv-stremio/static/stream/tv/${c.id}.json`);
    assert.equal(streams.length, 1);
    const url = new URL(streams[0].url);
    assert.equal(url.protocol, 'https:');
    assert.ok(TV_HOSTS.includes(url.hostname), url.hostname);
    assert.match(url.pathname, /\.m3u8$/);
    assert.equal(url.search, '', 'no token or query in an address');
  }
});

test('TV addon: only French and English channels', async () => {
  const { metas } = await file('../polyfin-tv-stremio/static/catalog/tv/chaines.json');
  for (const c of metas) {
    const { meta } = await file(`../polyfin-tv-stremio/static/meta/tv/${c.id}.json`);
    assert.ok(['fr', 'en'].includes(meta.language));
  }
});
