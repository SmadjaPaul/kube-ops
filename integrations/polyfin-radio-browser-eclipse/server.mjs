// Addon Eclipse « radios » pour Polyfin : sans dépendance, Node >= 20.
// Annuaire : radio-browser.info (communautaire, ouvert, sans clé). Chaque station est une piste dont
// streamURL est le flux de la radio elle-même : l'audio ne passe jamais par ce service.
// Seuls les flux HTTPS MP3 ou AAC sont gardés : un lecteur web en HTTPS refuse un flux HTTP.

const HOSTS = ["de1.api.radio-browser.info", "de2.api.radio-browser.info", "fi1.api.radio-browser.info"];
const TTL_MS = 60 * 60 * 1000;
const PAGE = 100; // taille d'une page rendue à Polyfin ; une rangée en garde jusqu'à ROW_LIMIT, servies par pages (skip)
const ROW_LIMIT = 2000;

// Contenu en français et en anglais seulement (choix du propriétaire) : l'annuaire est interrogé par langue.
export const LANGS = ["french", "english"];

// Rangées = bibliothèques Polyfin : peu nombreuses, le reste se trouve par la recherche (nom, genre).
export const ROWS = [
  { id: "top-fr", name: "Radios · France", params: { countrycode: "FR" }, langs: ["french"] },
  { id: "top-en", name: "Radios · anglophones", params: {}, langs: ["english"] },
  { id: "pop-rock", name: "Radios · pop et rock", variants: [{ tag: "pop" }, { tag: "rock" }] },
  { id: "jazz-classique", name: "Radios · jazz et classique", variants: [{ tag: "jazz" }, { tag: "classical" }] },
  { id: "electro-hiphop", name: "Radios · électro et hip-hop", variants: [{ tag: "electronic" }, { tag: "hip hop" }] },
  { id: "info-parole", name: "Radios · info et parole", variants: [{ tag: "news" }, { tag: "talk" }] },
];

export const manifest = {
  id: "dev.smadja.radios",
  name: "Radios",
  version: "0.1.0",
  description: "Annuaire radio-browser.info : radios en français et en anglais, flux directs HTTPS ; recherche par nom ou genre.",
  contentType: "music",
  resources: ["search", "stream", "catalog"],
  types: ["track"],
  catalogs: ROWS.map((r) => ({ id: r.id, type: "track", name: r.name })),
};

const httpsOnly = (u) => (typeof u === "string" && /^https:\/\//i.test(u) ? u : "");

export function formatOf(codec) {
  const c = String(codec ?? "").toUpperCase();
  if (c === "MP3") return "mp3";
  if (c.startsWith("AAC")) return "aac";
  return "";
}

// Station radio-browser -> piste Eclipse, ou null si elle ne convient pas.
export function toTrack(s) {
  const url = httpsOnly(s.url_resolved || s.url);
  const format = formatOf(s.codec);
  if (!s.stationuuid || !url || !format || s.lastcheckok === 0) return null;
  const langs = String(s.language ?? "").toLowerCase().split(/[,;/]/).map((l) => l.trim());
  if (!langs.some((l) => LANGS.includes(l))) return null;
  const tags = String(s.tags ?? "").split(",").map((t) => t.trim()).filter(Boolean).slice(0, 3).join(" · ");
  return {
    id: `r-${s.stationuuid}`,
    type: "track",
    title: String(s.name ?? "").trim().slice(0, 100) || "Radio",
    artist: [s.country, tags].filter(Boolean).join(" · ") || "Radio",
    album: "Radios en direct",
    format,
    streamURL: url,
  };
}

export function createService({ fetchImpl = fetch, now = Date.now, log = () => {} } = {}) {
  const cache = new Map(); // clé de requête -> { at, items }
  const stations = new Map(); // "r-<uuid>" -> { url, format }

  async function api(path, params) {
    const qs = new URLSearchParams({ hidebroken: "true", is_https: "true", order: "clickcount", reverse: "true", ...params });
    let last;
    for (const host of HOSTS) {
      try {
        const r = await fetchImpl(`https://${host}/json/${path}?${qs}`, {
          signal: AbortSignal.timeout(10000),
          headers: { "user-agent": "polyfin-radios/0.1", accept: "application/json" },
        });
        if (!r.ok) throw new Error(`HTTP ${r.status}`);
        const t = await r.text();
        if (t.length > 8 * 1024 * 1024) throw new Error("réponse trop grosse");
        return JSON.parse(t);
      } catch (e) { last = e; log(`annuaire ${host}: ${String(e.message).slice(0, 80)}`); }
    }
    throw last;
  }

  function remember(items) {
    for (const t of items) stations.set(t.id, { url: t.streamURL, format: t.format });
    return items;
  }

  // Une requête par langue (français, anglais), résultats entrelacés par popularité, doublons de nom retirés.
  // `variants` : plusieurs requêtes à fusionner (un genre chacune : l'annuaire exige tous les genres d'une liste).
  async function list(key, path, params, langs = LANGS, variants = [{}]) {
    const hit = cache.get(key);
    if (hit && now() - hit.at < TTL_MS) return hit.items;
    const queries = langs.flatMap((language) => variants.map((v) => ({ ...params, ...v, language })));
    const lists = await Promise.all(queries.map(async (q) => (await api(path, q)).map(toTrack).filter(Boolean)));
    const seen = new Set();
    const items = [];
    for (let i = 0; lists.some((l) => i < l.length); i++) {
      for (const l of lists) {
        const t = l[i];
        if (t && !seen.has(t.title.toLowerCase())) { seen.add(t.title.toLowerCase()); items.push(t); }
      }
    }
    cache.set(key, { at: now(), items: remember(items) });
    return items;
  }

  async function catalog(id) {
    const row = ROWS.find((r) => r.id === id);
    if (!row) return null;
    // Toute la rangée (jusqu'à ROW_LIMIT par requête, populaires d'abord), pas seulement le haut du classement :
    // les flux non conformes sont écartés après la requête, Polyfin lit le reste page par page.
    return { items: await list(`row:${id}`, "stations/search", { ...row.params, limit: String(ROW_LIMIT) }, row.langs, row.variants) };
  }

  async function search(q) {
    if (!q) return { albums: [], tracks: [] };
    const tracks = await list(`q:${q.toLowerCase()}`, "stations/search", { name: q, limit: "200" });
    if (tracks.length >= 50) return { albums: [], tracks };
    // Pas assez de résultats par le nom : on cherche aussi par genre.
    const byTag = await list(`t:${q.toLowerCase()}`, "stations/search", { tag: q, limit: "200" });
    const ids = new Set(tracks.map((t) => t.id));
    return { albums: [], tracks: [...tracks, ...byTag.filter((t) => !ids.has(t.id))] };
  }

  async function stream(id) {
    const hit = stations.get(id);
    if (hit) return hit;
    const m = id.match(/^r-([0-9a-f-]{36})$/);
    if (!m) return null;
    const t = toTrack((await api(`stations/byuuid/${m[1]}`, {}))[0] ?? {});
    if (!t) return null;
    remember([t]);
    return { url: t.streamURL, format: t.format };
  }

  return { catalog, search, stream };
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
        return c ? send(res, 200, { items: c.items.slice(skip, skip + PAGE) }) : send(res, 404, { error: "catalog" });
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

