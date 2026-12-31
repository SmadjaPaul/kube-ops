import test from "node:test";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { readFileSync, mkdtempSync, symlinkSync, writeFileSync } from "node:fs";
import { spawn } from "node:child_process";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { createHandler, createService, manifest, parseDuration, GENRES } from "./server.mjs";
// Radio addon checks: loaded here because this file is already played in CI.
import "../polyfin-radio-browser-eclipse/radio-browser.checks.mjs";

const RSS = `<?xml version="1.0"?><rss xmlns:itunes="x"><channel><title>Mon &amp; show</title>
<itunes:author>Radio</itunes:author><itunes:image href="http://img/x.jpg"/>
<item><title><![CDATA[Ep 2]]></title><guid>g2</guid><itunes:duration>01:02:03</itunes:duration>
<enclosure url="http://cdn/e2.mp3" type="audio/mpeg"/></item>
<item><title>Sans audio</title><guid>g0</guid></item>
<item><title>Ep 1</title><guid>g1</guid><itunes:duration>90</itunes:duration>
<enclosure url="https://cdn/e1.m4a" type="audio/mp4"/></item></channel></rss>`;
const FEED = "https://feeds.example/show.xml";
const ITUNES_SEARCH = JSON.stringify({ results: [
  { collectionId: 42, collectionName: "Hugo", artistName: "H", feedUrl: "http://feeds.example/show.xml", artworkUrl600: "https://a/600.jpg" },
  { collectionId: 43, collectionName: "SansFlux", artistName: "S" },
  { collectionId: 1724311426, collectionName: "Francais", artistName: "F", feedUrl: "https://feeds.example/show.xml" }] });

const EPISODES = JSON.stringify({ results: [
  { trackId: 900, trackName: "Épisode X", collectionName: "Show", artistName: "A", episodeUrl: "http://cdn/x.mp3", episodeFileExtension: "mp3", trackTimeMillis: 61000, artworkUrl600: "https://a/x.jpg" },
  { trackId: 901, trackName: "Sans audio" }] });

const CHART = JSON.stringify({ feed: { entry: [
  { "im:name": { label: "Show A" }, "im:artist": { label: "Art A" }, "im:image": [{ label: "http://i/55.png" }, { label: "http://i/170.png" }], id: { attributes: { "im:id": "555" } } },
  { "im:name": { label: "Mauvais" }, id: { attributes: { "im:id": "pas-un-nombre" } } }] } });

const fakeFetch = async (url) => {
  if (url.includes("/fr/rss/toppodcasts/") && url.includes("genre=1489")) return { ok: true, status: 200, text: async () => CHART };
  const ok = (body) => ({ ok: true, status: 200, text: async () => body });
  if (url === FEED) return ok(RSS);
  if (url.includes("/search?") && url.includes("entity=podcastEpisode")) return ok(EPISODES);
  if (url.includes("/search?")) return ok(ITUNES_SEARCH);
  if (url.includes("/lookup?id=42")) return ok(JSON.stringify({ results: [{ feedUrl: FEED }] }));
  if (url.includes("/lookup?id=77&") && url.includes("country=FR")) return ok(JSON.stringify({ results: [{ kind: "podcast", feedUrl: FEED }] }));
  if (url.includes("/lookup?id=77&")) return ok(JSON.stringify({ resultCount: 0, results: [] }));
  return { ok: false, status: 404, text: async () => "" };
};

async function run(fn) {
  const svc = createService({ fetchImpl: fakeFetch, shows: [{ feed: FEED }, { apple: 77 }] });
  const logs = [];
  const srv = createServer(createHandler(svc, (l) => logs.push(l)));
  await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  const base = `http://127.0.0.1:${srv.address().port}`;
  try { await fn(logs, async (p) => { const r = await fetch(base + p); return { status: r.status, cors: r.headers.get("access-control-allow-origin"), body: await r.json() }; }); }
  finally { srv.close(); }
}

test("manifest : contentType podcast, catalogue d'albums, ressources supportées", async () => {
  await run(async (logs, get) => {
    const r = await get("/manifest.json");
    assert.equal(r.body.contentType, "podcast");
    assert.deepEqual(r.body, manifest);
    assert.equal(r.cors, "*");
    assert.ok(r.body.resources.every((x) => ["search", "stream", "catalog"].includes(x)));
  });
});

test("catalogue, album, stream de bout en bout", async () => {
  await run(async (logs, get) => {
    const cat = (await get("/catalog/emissions")).body.items;
    assert.equal(cat.length, 2, "flux direct + émission Apple par identifiant");
    assert.equal(cat[0].title, "Mon & show");
    assert.equal(cat[1].id, "i-77");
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
  await run(async (logs, get) => {
    const s = (await get("/search?q=hugo")).body;
    assert.deepEqual(s.albums.map((a) => a.id), ["i-42", "i-1724311426"]);
    assert.equal((await get("/album/i-42")).body.tracks.length, 2);
    assert.equal((await get("/search?q=")).body.albums.length, 0);
  });
});

test("erreurs : inconnu 404, id invalide 404, amont en échec 502", async () => {
  await run(async (logs, get) => {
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
  for (const f of ["server.mjs", "main.mjs", "shows.json"]) {
    const src = readFileSync(new URL(f, import.meta.url), "utf8").trimEnd().split("\n");
    assert.ok(cm.includes(src.map((l) => (l ? "    " + l : "")).join("\n")), `${f} diverge`);
  }
});

test("main.mjs démarre quand il est lancé par un lien symbolique (ConfigMap Kubernetes)", async () => {
  const dir = mkdtempSync(join(tmpdir(), "podcasts-"));
  const here = fileURLToPath(new URL(".", import.meta.url));
  for (const f of ["server.mjs", "main.mjs"]) symlinkSync(join(here, f), join(dir, f));
  writeFileSync(join(dir, "shows.json"), "[]");
  const port = 20000 + Math.floor(Math.random() * 20000);
  const child = spawn(process.execPath, [join(dir, "main.mjs")], { env: { ...process.env, PORT: String(port), SHOWS_FILE: join(dir, "shows.json") }, stdio: "ignore" });
  try {
    let ok = false;
    for (let i = 0; i < 40 && !ok && child.exitCode === null; i++) {
      await new Promise((r) => setTimeout(r, 100));
      try { ok = (await fetch(`http://127.0.0.1:${port}/healthz`)).ok; } catch {}
    }
    assert.ok(ok, `le serveur ne répond pas (sortie ${child.exitCode})`);
  } finally { child.kill(); }
});

test("un id issu de la recherche se résout, même si le lookup Apple ne le connaît pas (régression 404)", async () => {
  await run(async (logs, get) => {
    const id = (await get("/search?q=francais")).body.albums.find((a) => a.title === "Francais").id;
    const r = await get(`/album/${id}`);
    assert.equal(r.status, 200);
    assert.equal(r.body.tracks.length, 2);
  });
});

test("lookup : réessaie par pays (FR puis US)", async () => {
  await run(async (logs, get) => {
    assert.equal((await get("/album/i-77")).status, 200);
  });
});

test("trace de requêtes : méthode, chemin, code, sans paramètres", async () => {
  await run(async (logs, get) => {
    await get("/search?q=secret-terme");
    await get("/album/zzz");
    await new Promise((r) => setTimeout(r, 20));
    assert.ok(logs.some((l) => /^GET \/search 200 \d+ms$/.test(l)), logs.join("|"));
    assert.ok(logs.some((l) => /^GET \/album\/zzz 404 /.test(l)));
    assert.ok(!logs.join("").includes("secret-terme"));
  });
});

test("recherche : les épisodes sortent comme pistes lisibles, sans audio ignoré", async () => {
  await run(async (logs, get) => {
    const s = (await get("/search?q=x")).body;
    assert.equal(s.tracks.length, 1);
    assert.equal(s.tracks[0].streamURL, "https://cdn/x.mp3");
    assert.equal(s.tracks[0].duration, 61);
    assert.equal((await get("/stream/e-900")).body.url, "https://cdn/x.mp3");
    assert.equal((await get("/stream/e-1")).status, 404);
  });
});

test("rangées par genre : manifeste et classement France, id invalides ignorés", async () => {
  await run(async (logs, get) => {
    const m = (await get("/manifest.json")).body;
    assert.ok(m.catalogs.some((c) => c.id === "top-1489" && c.type === "album" && c.name.startsWith("Actualités")));
    assert.equal(m.catalogs.length, 1 + GENRES.length);
    const items = (await get("/catalog/top-1489")).body.items;
    assert.deepEqual(items.map((i) => [i.id, i.title, i.artworkURL]), [["i-555", "Show A", "https://i/170.png"]]);
    assert.equal((await get("/catalog/top-9999")).status, 404);
    assert.equal((await get("/catalog/top-1303")).status, 502, "classement indisponible : erreur amont, pas de crash");
  });
});

test("gros flux (17 Mo) : lecture coupée, épisodes récents gardés, trace du troncage, pas d'écartement muet", async () => {
  const item = (i) => ["<item><title>E", i, "</title><guid>g", i, '</guid><enclosure url="https://cdn/e', i, '.mp3" type="audio/mpeg"/><description>', "x".repeat(2000), "</description></item>"].join("");
  let pulled = 0;
  const body = new ReadableStream({
    pull(ctrl) {
      if (pulled === 0) ctrl.enqueue(new TextEncoder().encode("<rss><channel><title>Gros</title>"));
      for (let k = 0; k < 20; k++) ctrl.enqueue(new TextEncoder().encode(item(pulled++)));
      if (pulled > 9000) ctrl.close(); // ~18 Mo si on lisait tout
    },
  });
  const logs = [];
  const svc = createService({ fetchImpl: async () => ({ ok: true, status: 200, body, text: async () => { throw new Error("lu en entier"); } }), shows: [{ feed: "https://big.example/f.xml" }], log: (l) => logs.push(l) });
  const cat = await svc.catalog("emissions");
  assert.equal(cat.items.length, 1, "le gros flux n'est plus écarté");
  const alb = await svc.album(cat.items[0].id);
  assert.equal(alb.tracks.length, 100);
  assert.equal(alb.tracks[0].title, "E0");
  assert.ok(pulled < 1000, `lecture coupée tôt (${pulled} items tirés)`);
  assert.ok(logs.some((l) => l.startsWith("flux tronqué: big.example")), logs.join("|"));
});

test("flux en échec : écarté avec une trace", async () => {
  const logs = [];
  const svc = createService({ fetchImpl: async () => ({ ok: false, status: 500, text: async () => "" }), shows: [{ feed: "https://down.example/f.xml" }], log: (l) => logs.push(l) });
  assert.equal((await svc.catalog("emissions")).items.length, 0);
  assert.ok(logs.some((l) => l.includes("émission écartée") && l.includes("HTTP 500")));
});
