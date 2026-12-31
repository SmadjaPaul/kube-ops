// Addon Eclipse « podcasts » pour Polyfin : sans dépendance, Node >= 20.
// Catalogue : liste d'émissions (shows.json, RSS) ; recherche : API publique Apple Podcasts.
// Les fichiers audio ne passent jamais par ce service : streamURL pointe l'hébergeur de l'émission.
import { createHash } from "node:crypto";

const ITUNES = "https://itunes.apple.com";
const TTL_MS = 30 * 60 * 1000;
const MAX_EPISODES = 100;
// Lecture bornée d'un flux : les épisodes récents sont en tête, on s'arrête après MAX_EPISODES items
// ou MAX_FEED_BYTES (un flux d'émission quotidienne peut dépasser 17 Mo ; on n'en garde pas plus de 6 Mio en mémoire).
const MAX_FEED_BYTES = 6 * 1024 * 1024;

// Classements Apple Podcasts France par genre (identifiants des genres Apple) : une rangée par genre.
export const GENRES = [
  ["1489", "Actualités"], ["1324", "Société et culture"], ["1487", "Histoire"], ["1533", "Sciences"],
  ["1303", "Humour"], ["1545", "Sport"], ["1321", "Business"], ["1304", "Éducation"], ["1318", "Technologie"],
  ["1512", "Santé et bien-être"], ["1488", "Faits divers"], ["1301", "Arts"], ["1309", "TV et cinéma"],
  ["1310", "Musique"], ["1305", "Enfants et famille"],
];

export const manifest = {
  id: "dev.smadja.podcasts",
  name: "Podcasts",
  version: "0.1.0",
  description: "Recherche Apple Podcasts et émissions suivies (RSS) ; audio direct depuis l'hébergeur.",
  contentType: "podcast",
  resources: ["search", "stream", "catalog"],
  types: ["album", "track"],
  catalogs: [
    { id: "emissions", type: "album", name: "Mes podcasts" },
    ...GENRES.map(([id, name]) => ({ id: `top-${id}`, type: "album", name: `${name} · top France` })),
  ],
};

const sha = (s) => createHash("sha1").update(s).digest("hex").slice(0, 12);

const decodeEntities = (s) =>
  s
    .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1")
    .replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"')
    .replace(/&#39;|&apos;/g, "'").replace(/&amp;/g, "&").trim();

// Lecture sans RegExp construite : les noms de balises sont des constantes, mais la règle
// semgrep l'interdit ; indexOf suffit et reste linéaire.
const openAt = (xml, name, from = 0) => {
  const lower = xml.toLowerCase();
  const needle = `<${name.toLowerCase()}`;
  for (let i = lower.indexOf(needle, from); i !== -1; i = lower.indexOf(needle, i + 1)) {
    const c = lower[i + needle.length];
    if (c === ">" || c === "/" || c === " " || c === "\n" || c === "\t" || c === "\r") return i;
  }
  return -1;
};
const tag = (xml, name) => {
  const i = openAt(xml, name);
  if (i === -1) return "";
  const gt = xml.indexOf(">", i);
  if (gt === -1 || xml[gt - 1] === "/") return "";
  const end = xml.toLowerCase().indexOf(`</${name.toLowerCase()}>`, gt);
  return end === -1 ? "" : decodeEntities(xml.slice(gt + 1, end));
};
const attr = (xml, name, a) => {
  const i = openAt(xml, name);
  if (i === -1) return "";
  const el = xml.slice(i, xml.indexOf(">", i) + 1);
  const k = el.indexOf(` ${a}="`);
  if (k === -1) return "";
  const v = k + a.length + 3;
  return decodeEntities(el.slice(v, el.indexOf('"', v)));
};

export function parseDuration(s) {
  if (!s) return undefined;
  if (/^\d+$/.test(s)) return Number(s);
  const p = s.split(":").map(Number);
  if (p.some(Number.isNaN) || p.length > 3) return undefined;
  return p.reduce((a, n) => a * 60 + n, 0);
}

const httpsOnly = (u) => (u && /^https?:\/\//i.test(u) ? u.replace(/^http:\/\//i, "https://") : "");

export function parseFeed(xml) {
  const head = xml.split(/<item[\s>]/i)[0];
  const show = {
    title: tag(head, "title"),
    artist: tag(head, "itunes:author") || tag(head, "managingEditor") || tag(head, "title"),
    description: tag(head, "description").slice(0, 500),
    artworkURL: httpsOnly(attr(head, "itunes:image", "href") || tag(tag(head, "image"), "url")),
  };
  const episodes = [];
  for (const m of xml.matchAll(/<item[\s>][\s\S]*?<\/item>/gi)) {
    const it = m[0];
    const url = httpsOnly(attr(it, "enclosure", "url"));
    if (!url) continue;
    const guid = tag(it, "guid") || url;
    episodes.push({
      key: sha(guid),
      title: tag(it, "title") || "Épisode",
      duration: parseDuration(tag(it, "itunes:duration")),
      artworkURL: httpsOnly(attr(it, "itunes:image", "href")) || show.artworkURL,
      streamURL: url,
      format: /mp4|m4a|aac/i.test(attr(it, "enclosure", "type")) ? "m4a" : "mp3",
    });
    if (episodes.length >= MAX_EPISODES) break;
  }
  return { show, episodes };
}

export function createService({ fetchImpl = fetch, shows = [], now = Date.now, log = () => {} } = {}) {
  const cache = new Map(); // feedUrl -> { at, data }
  // shows.json : { feed } (RSS direct) ou { apple } (identifiant Apple Podcasts, flux retrouvé par lookup)
  const curated = new Map(shows.filter((s) => s.feed).map((s) => [`s-${sha(s.feed)}`, s.feed]));
  const featured = shows.map((s) => (s.apple ? `i-${s.apple}` : `s-${sha(s.feed)}`));
  const episodes = new Map(); // "e-<trackId>" -> { url, format }, rempli par la recherche
  const seen = new Map(); // "i-<id>" -> flux, rempli par la recherche (le lookup Apple dépend du pays)

  async function request(url) {
    const r = await fetchImpl(url, { redirect: "follow", signal: AbortSignal.timeout(15000), headers: { "user-agent": "polyfin-podcasts/0.1" } });
    if (!r.ok) throw new Error(`HTTP ${r.status}`);
    return r;
  }

  // Réponses JSON (Apple) : petites, lues en entier.
  async function getText(url) {
    const t = await (await request(url)).text();
    if (t.length > MAX_FEED_BYTES) throw new Error("réponse trop grosse");
    return t;
  }

  // Flux RSS : lecture en continu, coupée après MAX_EPISODES items ou MAX_FEED_BYTES, puis fermée proprement.
  async function getFeedText(url) {
    const r = await request(url);
    if (!r.body?.getReader) return (await r.text()).slice(0, MAX_FEED_BYTES);
    const reader = r.body.getReader();
    const dec = new TextDecoder();
    let text = "", items = 0, truncated = false;
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      const chunk = dec.decode(value, { stream: true });
      items += chunk.split("</item>").length - 1;
      text += chunk;
      if (items >= MAX_EPISODES || text.length >= MAX_FEED_BYTES) { truncated = true; await reader.cancel(); break; }
    }
    if (truncated) {
      const end = text.lastIndexOf("</item>");
      if (end !== -1) text = text.slice(0, end + 7) + "</channel></rss>";
      log(`flux tronqué: ${new URL(url).host} après ${Math.min(items, MAX_EPISODES)} épisodes, ${Math.round(text.length / 1024)} Kio gardés`);
    }
    return text;
  }

  async function loadFeed(feedUrl) {
    const hit = cache.get(feedUrl);
    if (hit && now() - hit.at < TTL_MS) return hit.data;
    const data = parseFeed(await getFeedText(feedUrl));
    cache.set(feedUrl, { at: now(), data });
    return data;
  }

  // identifiant d'album : "s-<hash>" (liste) ou "i-<collectionId>" (Apple, flux retrouvé par lookup)
  async function feedFor(albumId) {
    if (curated.has(albumId)) return curated.get(albumId);
    const m = albumId.match(/^i-(\d{1,12})$/);
    if (!m) return null;
    if (seen.has(albumId)) return seen.get(albumId);
    // Le catalogue Apple est par pays : une émission française est absente du lookup américain.
    for (const country of ["FR", "US"]) {
      const j = JSON.parse(await getText(`${ITUNES}/lookup?id=${m[1]}&entity=podcast&country=${country}`));
      const feed = j.results?.find((r) => r.feedUrl)?.feedUrl;
      if (feed) { seen.set(albumId, httpsOnly(feed)); return seen.get(albumId); }
    }
    return null;
  }

  const albumItem = (id, show, extra = {}) => ({
    id, title: show.title, artist: show.artist, artworkURL: show.artworkURL, ...extra,
  });

  async function album(id) {
    const feed = await feedFor(id);
    if (!feed) return null;
    const { show, episodes } = await loadFeed(feed);
    return {
      ...albumItem(id, show, { description: show.description, trackCount: episodes.length }),
      tracks: episodes.map((e) => ({
        id: `${id}~${e.key}`, title: e.title, artist: show.artist, album: show.title,
        duration: e.duration, artworkURL: e.artworkURL, format: e.format, streamURL: e.streamURL,
      })),
    };
  }

  const charts = new Map(); // genre -> { at, items }
  async function chart(genre) {
    const hit = charts.get(genre);
    if (hit && now() - hit.at < 6 * TTL_MS) return hit.items;
    const j = JSON.parse(await getText(`${ITUNES}/fr/rss/toppodcasts/limit=50/genre=${genre}/json`));
    const entries = j.feed?.entry ?? [];
    const items = entries.flatMap((e) => {
      const cid = e.id?.attributes?.["im:id"];
      if (!/^\d{1,12}$/.test(cid ?? "")) return [];
      const img = e["im:image"]?.at(-1)?.label;
      return [{ type: "album", id: `i-${cid}`, title: e["im:name"]?.label ?? "", artist: e["im:artist"]?.label ?? "", artworkURL: httpsOnly(img) }];
    });
    charts.set(genre, { at: now(), items });
    return items;
  }

  async function catalog(id) {
    const g = id.match(/^top-(\d{4})$/);
    if (g) return GENRES.some(([gid]) => gid === g[1]) ? { items: await chart(g[1]) } : null;
    if (id !== "emissions") return null;
    const items = await Promise.all(featured.map(async (aid) => {
      try {
        const feed = await feedFor(aid);
        return feed ? albumItem(aid, (await loadFeed(feed)).show, { type: "album" }) : null;
      } catch (e) { log(`émission écartée ${aid}: ${String(e.message).slice(0, 100)}`); return null; }
    }));
    return { items: items.filter(Boolean) };
  }

  async function appleSearch(q, entity) {
    const u = `${ITUNES}/search?media=podcast&entity=${entity}&country=FR&limit=25&term=${encodeURIComponent(q)}`;
    try { return JSON.parse(await getText(u)).results ?? []; } catch { return []; }
  }

  async function search(q) {
    if (!q) return { albums: [], tracks: [] };
    // Émissions et épisodes ensemble : Polyfin n'affiche pas toujours les deux familles.
    const [shows_, eps] = await Promise.all([appleSearch(q, "podcast"), appleSearch(q, "podcastEpisode")]);
    const found = shows_.filter((r) => r.collectionId && r.feedUrl);
    for (const r of found) seen.set(`i-${r.collectionId}`, httpsOnly(r.feedUrl));
    const albums = found.map((r) => ({
      id: `i-${r.collectionId}`, title: r.collectionName, artist: r.artistName,
      artworkURL: httpsOnly(r.artworkUrl600 || r.artworkUrl100), trackCount: r.trackCount,
    }));
    const tracks = [];
    for (const r of eps) {
      const url = httpsOnly(r.episodeUrl);
      if (!r.trackId || !url) continue;
      const format = /m4a|mp4|aac/i.test(r.episodeFileExtension ?? "") ? "m4a" : "mp3";
      episodes.set(`e-${r.trackId}`, { url, format });
      tracks.push({
        id: `e-${r.trackId}`, title: r.trackName, artist: r.artistName ?? r.collectionName, album: r.collectionName,
        duration: r.trackTimeMillis ? Math.round(r.trackTimeMillis / 1000) : undefined,
        artworkURL: httpsOnly(r.artworkUrl600 || r.artworkUrl160), format, streamURL: url,
      });
    }
    return { albums, tracks };
  }

  async function stream(trackId) {
    if (trackId.startsWith("e-")) {
      const e = episodes.get(trackId);
      return e ? { url: e.url, format: e.format } : null; // après un redémarrage, Polyfin rejoue la recherche ; streamURL est aussi dans la piste
    }
    const [aid, key] = trackId.split("~");
    const a = aid && key ? await album(aid) : null;
    const t = a?.tracks.find((x) => x.id === trackId);
    return t ? { url: t.streamURL, format: t.format } : null;
  }

  return { album, catalog, search, stream };
}

export function createHandler(svc, log = (l) => console.log(l)) {
  const CORS = { "access-control-allow-origin": "*", "access-control-allow-headers": "*" };
  const send = (res, code, body) => {
    res.writeHead(code, { ...CORS, "content-type": "application/json; charset=utf-8" });
    res.end(JSON.stringify(body));
  };
  return async (req, res) => {
    if (req.method === "OPTIONS") { res.writeHead(204, CORS); return res.end(); }
    if (req.method !== "GET") return send(res, 405, { error: "method" });
    const url = new URL(req.url, "http://x");
    // Trace minimale : méthode, chemin, code, durée. Jamais d'en-tête ni de paramètre de requête.
    const t0 = Date.now();
    res.on("finish", () => log(`${req.method} ${url.pathname} ${res.statusCode} ${Date.now() - t0}ms`));
    const seg = url.pathname.split("/").filter(Boolean).map(decodeURIComponent);
    try {
      if (url.pathname === "/healthz") return send(res, 200, { ok: true });
      if (url.pathname === "/manifest.json") return send(res, 200, manifest);
      if (seg[0] === "search") return send(res, 200, await svc.search(url.searchParams.get("q")?.slice(0, 100) ?? ""));
      if (seg[0] === "catalog" && seg[1]) {
        const c = await svc.catalog(seg[1]);
        const skip = Number(url.searchParams.get("skip") ?? 0) || 0;
        return c ? send(res, 200, { items: c.items.slice(skip, skip + 100) }) : send(res, 404, { error: "catalog" });
      }
      if (seg[0] === "album" && seg[1]) {
        const a = await svc.album(seg[1]);
        return a ? send(res, 200, a) : send(res, 404, { error: "album" });
      }
      if (seg[0] === "stream" && seg[1]) {
        const s = await svc.stream(seg[1]);
        return s ? send(res, 200, s) : send(res, 404, { error: "stream" });
      }
      return send(res, 404, { error: "not found" });
    } catch (e) {
      return send(res, 502, { error: "amont", detail: String(e.message).slice(0, 120) });
    }
  };
}
