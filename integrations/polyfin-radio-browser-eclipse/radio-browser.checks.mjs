import test from "node:test";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { createHandler, createService, manifest, toTrack, formatOf, ROWS, LANGS } from "./server.mjs";

const U1 = "11111111-1111-1111-1111-111111111111";
const U2 = "22222222-2222-2222-2222-222222222222";
const st = (o) => ({ stationuuid: U1, name: "FIP", url_resolved: "https://icecast.example/fip.mp3", codec: "MP3", country: "France", tags: "jazz,pop,eclectic,rock", language: "french", lastcheckok: 1, ...o });

const calls = [];
const fakeFetch = async (url) => {
  calls.push(url);
  const ok = (body) => ({ ok: true, status: 200, text: async () => JSON.stringify(body) });
  if (url.includes("de1.api") && url.includes("name=down")) return { ok: false, status: 503, text: async () => "" };
  if (url.includes("name=down")) return ok([st({ name: "Secours" })]);
  if (url.includes("/stations/byuuid/" + U2)) return ok([st({ stationuuid: U2, name: "Par uuid", codec: "AAC+" })]);
  if (url.includes("countrycode=FR")) return ok([
    st(),
    st({ stationuuid: U2, name: "http", url_resolved: "http://clair.example/x.mp3" }),
    st({ stationuuid: "3", name: "ogg", codec: "OGG" }),
    st({ stationuuid: "4", name: "hs", lastcheckok: 0 }),
    st({ stationuuid: "5", name: "fip" }),
  ]);
  if (url.includes("name=jazz")) return ok([st({ name: "Jazz FM" })]);
  if (url.includes("tag=jazz")) return ok([st({ stationuuid: "6", name: "Autre jazz" }), st({ name: "Jazz FM" })]);
  return ok([]);
};

async function run(fn) {
  const logs = [];
  const svc = createService({ fetchImpl: fakeFetch, log: (l) => logs.push(l) });
  const srv = createServer(createHandler(svc, (l) => logs.push(l)));
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  const base = `http://127.0.0.1:${srv.address().port}`;
  try { await fn(logs, async (p) => { const r = await fetch(base + p); return { status: r.status, body: await r.json() }; }); }
  finally { srv.close(); }
}

test("manifeste : musique, pistes, une rangée par ROWS", async () => {
  await run(async (_l, get) => {
    const r = await get("/manifest.json");
    assert.deepEqual(r.body, manifest);
    assert.equal(r.body.contentType, "music");
    assert.deepEqual(r.body.catalogs.map((c) => c.id), ROWS.map((x) => x.id));
    assert.ok(r.body.catalogs.every((c) => c.type === "track"));
    assert.ok(r.body.resources.every((x) => ["search", "stream", "catalog"].includes(x)));
  });
});

test("toTrack : HTTPS MP3 ou AAC en service seulement, sans image tierce", () => {
  assert.equal(formatOf("AAC+"), "aac");
  assert.equal(formatOf("OGG"), "");
  const t = toTrack(st());
  assert.deepEqual(t, { id: `r-${U1}`, type: "track", title: "FIP", artist: "France · jazz · pop · eclectic", album: "Radios en direct", format: "mp3", streamURL: "https://icecast.example/fip.mp3" });
  assert.equal(toTrack(st({ url_resolved: "http://x/y.mp3" })), null);
  assert.equal(toTrack(st({ codec: "OGG" })), null);
  assert.equal(toTrack(st({ lastcheckok: 0 })), null);
  assert.equal(toTrack({ name: "sans uuid" }), null);
});

test("rangée : filtre les flux, retire les doublons de nom, interroge l'annuaire en HTTPS filtré", async () => {
  calls.length = 0;
  await run(async (_l, get) => {
    const r = await get("/catalog/top-fr");
    assert.deepEqual(r.body.items.map((i) => i.title), ["FIP"]);
    assert.ok(calls[0].startsWith("https://de1.api.radio-browser.info/json/stations/search?"));
    assert.ok(calls[0].includes("is_https=true") && calls[0].includes("hidebroken=true"));
    assert.equal((await get("/catalog/inconnue")).status, 404);
  });
});

test("recherche : par nom, complétée par genre sans doublon ; vide si pas de terme", async () => {
  await run(async (_l, get) => {
    const r = await get("/search?q=jazz");
    assert.deepEqual(r.body.tracks.map((t) => t.title), ["Jazz FM", "Autre jazz"]);
    assert.deepEqual((await get("/search?q=")).body, { albums: [], tracks: [] });
  });
});

test("annuaire en panne : repli sur le serveur suivant, trace sans paramètre de requête", async () => {
  await run(async (logs, get) => {
    const r = await get("/search?q=down");
    assert.equal(r.body.tracks[0].title, "Secours");
    assert.ok(logs.some((l) => l.includes("annuaire de1.api.radio-browser.info: HTTP 503")));
    assert.ok(logs.every((l) => !l.includes("down")));
  });
});

test("stream : station connue en mémoire, sinon relue par uuid ; identifiant invalide refusé", async () => {
  await run(async (_l, get) => {
    assert.deepEqual((await get(`/stream/r-${U2}`)).body, { url: "https://icecast.example/fip.mp3", format: "aac" });
    assert.equal((await get("/stream/r-pas-un-uuid")).status, 404);
  });
});

test("français et anglais seulement : filtre de langue, une requête par langue, un genre par requête", async () => {
  assert.deepEqual(LANGS, ["french", "english"]);
  assert.equal(toTrack(st({ language: "german" })), null);
  assert.equal(toTrack(st({ language: "" })), null);
  assert.ok(toTrack(st({ language: "German, English" })));
  calls.length = 0;
  await run(async (_l, get) => {
    await get("/catalog/top-en");
    assert.equal(calls.length, 1);
    assert.ok(calls[0].includes("language=english") && !calls[0].includes("countrycode"));
    calls.length = 0;
    await get("/catalog/pop-rock");
    assert.equal(calls.length, 4, "2 langues x 2 genres");
    assert.ok(calls.some((u) => u.includes("tag=pop") && u.includes("language=french")));
    assert.ok(calls.some((u) => u.includes("tag=rock") && u.includes("language=english")));
    assert.ok(calls.every((u) => !u.includes("tagList")));
  });
});

test("rangée complète : jusqu'à 2000 stations demandées, servie par pages de 100", async () => {
  const many = Array.from({ length: 250 }, (_, i) => st({ stationuuid: `u${i}`, name: `Radio ${i}` }));
  const svc = createService({ fetchImpl: async (u) => ({ ok: true, status: 200, text: async () => JSON.stringify(u.includes("language=french") ? many : []) }) });
  const srv = createServer(createHandler(svc, () => {}));
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  try {
    const base = `http://127.0.0.1:${srv.address().port}`;
    const page = async (skip) => (await (await fetch(`${base}/catalog/top-fr?skip=${skip}`)).json()).items;
    assert.equal((await page(0)).length, 100);
    assert.equal((await page(200)).length, 50);
    assert.equal((await page(300)).length, 0);
  } finally { srv.close(); }
});
