import test from "node:test";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { readFileSync } from "node:fs";
import { createHandler, createService, manifest, parseDuration } from "./server.mjs";

const RSS = `<?xml version="1.0"?><rss xmlns:itunes="x"><channel><title>Mon &amp; show</title>
<itunes:author>Radio</itunes:author><itunes:image href="http://img/x.jpg"/>
<item><title><![CDATA[Ep 2]]></title><guid>g2</guid><itunes:duration>01:02:03</itunes:duration>
<enclosure url="http://cdn/e2.mp3" type="audio/mpeg"/></item>
<item><title>Sans audio</title><guid>g0</guid></item>
<item><title>Ep 1</title><guid>g1</guid><itunes:duration>90</itunes:duration>
<enclosure url="https://cdn/e1.m4a" type="audio/mp4"/></item></channel></rss>`;
const FEED = "https://feeds.example/show.xml";
const ITUNES_SEARCH = JSON.stringify({ results: [
  { collectionId: 42, collectionName: "Hugo", artistName: "H", feedUrl: "http://f/x.xml", artworkUrl600: "https://a/600.jpg" },
  { collectionId: 43, collectionName: "SansFlux", artistName: "S" }] });

const fakeFetch = async (url) => {
  const ok = (body) => ({ ok: true, status: 200, text: async () => body });
  if (url === FEED) return ok(RSS);
  if (url.includes("/search?")) return ok(ITUNES_SEARCH);
  if (url.includes("/lookup?id=42")) return ok(JSON.stringify({ results: [{ feedUrl: FEED }] }));
  return { ok: false, status: 404, text: async () => "" };
};

async function run(fn) {
  const svc = createService({ fetchImpl: fakeFetch, shows: [{ feed: FEED }] });
  const srv = createServer(createHandler(svc));
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  const base = `http://127.0.0.1:${srv.address().port}`;
  try { await fn(async (p) => { const r = await fetch(base + p); return { status: r.status, cors: r.headers.get("access-control-allow-origin"), body: await r.json() }; }); }
  finally { srv.close(); }
}

test("manifest : contentType podcast, catalogue d'albums, ressources supportées", async () => {
  await run(async (get) => {
    const r = await get("/manifest.json");
    assert.equal(r.body.contentType, "podcast");
    assert.deepEqual(r.body, manifest);
    assert.equal(r.cors, "*");
    assert.ok(r.body.resources.every((x) => ["search", "stream", "catalog"].includes(x)));
  });
});

test("catalogue, album, stream de bout en bout", async () => {
  await run(async (get) => {
    const cat = (await get("/catalog/emissions")).body.items;
    assert.equal(cat.length, 1);
    assert.equal(cat[0].title, "Mon & show");
    assert.equal(cat[0].artworkURL, "https://img/x.jpg");
    const alb = (await get(`/album/${cat[0].id}`)).body;
    assert.equal(alb.tracks.length, 2, "l'item sans audio est ignoré");
    assert.equal(alb.tracks[0].duration, 3723);
    assert.equal(alb.tracks[0].streamURL, "https://cdn/e2.mp3");
    assert.equal(alb.tracks[1].format, "m4a");
    const st = (await get(`/stream/${encodeURIComponent(alb.tracks[1].id)}`)).body;
    assert.equal(st.url, "https://cdn/e1.m4a");
  });
});

test("recherche Apple : albums avec flux uniquement, album résolu par lookup", async () => {
  await run(async (get) => {
    const s = (await get("/search?q=hugo")).body;
    assert.deepEqual(s.albums.map((a) => a.id), ["i-42"]);
    assert.equal((await get("/album/i-42")).body.tracks.length, 2);
    assert.equal((await get("/search?q=")).body.albums.length, 0);
  });
});

test("erreurs : inconnu 404, id invalide 404, amont en échec 502", async () => {
  await run(async (get) => {
    assert.equal((await get("/album/zzz")).status, 404);
    assert.equal((await get("/stream/s-x~y")).status, 404);
    assert.equal((await get("/album/i-999")).status, 502);
    assert.equal((await get("/catalog/autre")).status, 404);
  });
});

test("durées", () => {
  assert.equal(parseDuration("12:30"), 750);
  assert.equal(parseDuration("abc"), undefined);
});

test("configmap.yaml est la copie à jour de server.mjs et shows.json (lancer sync.py sinon)", () => {
  const cm = readFileSync(new URL("../../k8s/applications/media/polyfin-podcasts/configmap.yaml", import.meta.url), "utf8");
  for (const f of ["server.mjs", "shows.json"]) {
    const src = readFileSync(new URL(f, import.meta.url), "utf8").trimEnd().split("\n");
    assert.ok(cm.includes(src.map((l) => (l ? "    " + l : "")).join("\n")), `${f} diverge`);
  }
});
