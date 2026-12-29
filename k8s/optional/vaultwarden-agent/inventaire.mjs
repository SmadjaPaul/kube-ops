#!/usr/bin/env node
// Inventaire du coffre pour l'agent d'une personne (PRD-231, usage 2 : informations non secretes).
//
// Rend, pour UNE personne, ce qu'elle a rangé dans sa collection « Agent/<slug> » : nom de l'entree, sites (noms
// d'hote), identifiant (si elle le permet). Jamais un mot de passe, un code a usage unique, une note, un champ
// personnalise, une carte ou une piece jointe : la liste des champs rendus est FERMEE (`projeter`), tout le reste est
// jete avant de repondre. Lecture seule : aucune route n'ecrit dans le coffre.
//
// Un compte Vaultwarden de lecture (membre de l'organisation, en lecture sur les collections « Agent/* ») dechiffre par
// la CLI `bw`. La personne choisit ce qu'elle partage en mettant une entree dans sa collection, ou en l'en retirant.
// Par entree, un champ personnalise « agent » : `site` (le nom et le site, sans l'identifiant) ou `non` (entree masquee).
//
// Pas de dependance : Node 24+, `bw` dans le PATH. Voir README.md.
import { execFile } from "node:child_process";
import { createHash, timingSafeEqual } from "node:crypto";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";

export const PREFIXE = "Agent/";
const LOGIN = 1; // type « identifiant » de Bitwarden : les cartes (3), identites (4) et notes (2) ne sortent jamais.
const NIVEAUX = new Set(["identifiant", "site"]);

const court = (v, n) => (typeof v === "string" ? v.trim().slice(0, n) : "");

/** Noms d'hote des adresses http(s) d'une entree. Ni chemin, ni parametre, ni autorisation d'URL. */
export function hotes(uris) {
  const out = new Set();
  for (const u of Array.isArray(uris) ? uris : []) {
    try {
      const url = new URL(u?.uri);
      if (url.protocol === "https:" || url.protocol === "http:") out.add(url.hostname.toLowerCase());
    } catch {
      /* adresse non analysable (application mobile, texte libre) : ignoree */
    }
  }
  return [...out].sort().slice(0, 10);
}

/** Niveau de partage choisi par la personne sur l'entree : `identifiant` (defaut), `site`, ou `non` (masquee). */
export function niveau(item) {
  const champ = (Array.isArray(item?.fields) ? item.fields : []).find(
    (f) => typeof f?.name === "string" && f.name.trim().toLowerCase() === "agent",
  );
  const v = typeof champ?.value === "string" ? champ.value.trim().toLowerCase() : "";
  if (v === "non") return "non";
  return NIVEAUX.has(v) ? v : "identifiant";
}

/** Le seul endroit ou une entree devient une reponse. Liste fermee de champs : ajouter un champ = changer le test. */
export function projeter(items, collectionId, slug) {
  const comptes = [];
  let masques = 0;
  for (const item of Array.isArray(items) ? items : []) {
    if (item?.type !== LOGIN || item.deletedDate) continue;
    if (!Array.isArray(item.collectionIds) || !item.collectionIds.includes(collectionId)) continue; // garde en double
    const n = niveau(item);
    if (n === "non") {
      masques += 1;
      continue;
    }
    const compte = {
      ref: createHash("sha256").update(`${slug}:${item.id}`).digest("hex").slice(0, 10),
      nom: court(item.name, 120),
      sites: hotes(item.login?.uris),
      partage: n,
      modifie: typeof item.revisionDate === "string" ? item.revisionDate.slice(0, 10) : null,
    };
    if (n === "identifiant") compte.identifiant = court(item.login?.username, 200) || null;
    comptes.push(compte);
  }
  comptes.sort((a, b) => a.nom.localeCompare(b.nom) || a.ref.localeCompare(b.ref));
  return { comptes, masques };
}

/** Cle d'une personne : sha256(graine:coffre:sujet), meme forme que les autres connexions (assistants-acces.md). */
export const cle = (graine, sujet) => createHash("sha256").update(`${graine}:coffre:${sujet}`).digest("hex");

const sha = (s) => createHash("sha256").update(s).digest();

export function personnesParCle(graine, personnes) {
  const table = new Map();
  for (const p of personnes) {
    if (!/^[a-z0-9-]{1,32}$/.test(p.slug) || typeof p.sujet !== "string" || !p.sujet) throw new Error("personne invalide");
    table.set(sha(cle(graine, p.sujet)).toString("hex"), p.slug);
  }
  return table;
}

export function identifier(table, entete) {
  const m = /^Bearer ([0-9a-f]{64})$/.exec(entete ?? "");
  if (!m) return null;
  const empreinte = sha(m[1]);
  let trouve = null;
  for (const [k, slug] of table) {
    // parcours complet : pas de sortie anticipee qui dirait quelle entree a repondu
    if (timingSafeEqual(Buffer.from(k, "hex"), empreinte)) trouve = slug;
  }
  return trouve;
}

// ---- CLI Bitwarden -------------------------------------------------------------------------------------------------

export function lanceur(bw, env) {
  return (args) =>
    new Promise((resolve, reject) => {
      execFile(
        bw,
        [...args, "--nointeraction"],
        { env, maxBuffer: 16 * 1024 * 1024, timeout: 60_000 },
        (err, stdout, stderr) => {
          // Un echec ne remonte jamais la sortie standard : elle peut contenir des secrets.
          if (err) return reject(new Error(`bw ${args[0]} ${args[1] ?? ""} : echec (${String(stderr).slice(0, 80).replace(/\s+/g, " ")})`));
          resolve(stdout);
        },
      );
    });
}

export function inventaire(run) {
  let synchro = null;
  let dernier = 0;
  const sync = () => {
    // une synchronisation a la fois ; le retrait d'une entree doit se voir vite : au plus 5 s de retard
    if (synchro) return synchro;
    if (Date.now() - dernier < 5000) return Promise.resolve();
    synchro = run(["sync", "--force"]).finally(() => {
      dernier = Date.now();
      synchro = null;
    });
    return synchro;
  };
  return async (slug) => {
    await sync();
    const collections = JSON.parse(await run(["list", "collections"]));
    const nom = `${PREFIXE}${slug}`;
    const col = collections.filter((c) => c?.name === nom);
    if (col.length !== 1) return { personne: slug, collection: nom, collection_trouvee: col.length === 1, comptes: [], masques: 0 };
    const items = JSON.parse(await run(["list", "items", "--collectionid", col[0].id]));
    const { comptes, masques } = projeter(items, col[0].id, slug);
    return { personne: slug, collection: nom, collection_trouvee: true, comptes, masques };
  };
}

export function serveur({ table, lire, pret }) {
  return createServer(async (req, res) => {
    const rep = (code, corps) => {
      res.writeHead(code, { "content-type": "application/json", "cache-control": "no-store" });
      res.end(JSON.stringify(corps));
    };
    try {
      if (req.method !== "GET") return rep(405, { erreur: "methode" });
      if (req.url === "/v1/sante") return (await pret()) ? rep(200, { ok: true }) : rep(503, { ok: false });
      if (req.url !== "/v1/inventaire") return rep(404, { erreur: "route" });
      const slug = identifier(table, req.headers.authorization);
      if (!slug) return rep(401, { erreur: "cle" });
      return rep(200, { ...(await lire(slug)), genere: new Date().toISOString() });
    } catch (e) {
      console.error(JSON.stringify({ niveau: "erreur", message: String(e.message).slice(0, 200) }));
      return rep(502, { erreur: "coffre indisponible" });
    }
  });
}

// ---- demarrage -----------------------------------------------------------------------------------------------------

async function ouvrir(run, env, bw) {
  // Session deja fournie (essais) : rien a faire. Sinon : serveur, connexion par cle d'API, deverrouillage par fichier.
  if (env.BW_SESSION) return env.BW_SESSION;
  await run(["config", "server", env.COFFRE_URL]);
  await run(["login", "--apikey"]).catch(() => {}); // deja connecte : la commande refuse, le deverrouillage suffit
  return (await run(["unlock", "--passwordfile", env.COFFRE_MOT_DE_PASSE_FICHIER, "--raw"])).trim();
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const e = process.env;
  const bw = e.BW_BIN ?? "bw";
  const base = { PATH: e.PATH, HOME: e.HOME, BITWARDENCLI_APPDATA_DIR: e.BITWARDENCLI_APPDATA_DIR, NODE_EXTRA_CA_CERTS: e.NODE_EXTRA_CA_CERTS,
    BW_CLIENTID: e.BW_CLIENTID, BW_CLIENTSECRET: e.BW_CLIENTSECRET };
  const graine = readFileSync(e.GRAINE_FICHIER, "utf8").trim();
  const personnes = JSON.parse(readFileSync(e.PERSONNES_FICHIER, "utf8")).personnes;
  const table = personnesParCle(graine, personnes);
  let env = { ...base };
  const run = (args) => lanceur(bw, env)(args);
  env.BW_SESSION = await ouvrir(run, { ...e, ...env }, bw);
  const lire = inventaire(run);
  const pret = async () => {
    try {
      return JSON.parse(await run(["status"])).status === "unlocked";
    } catch {
      return false;
    }
  };
  serveur({ table, lire, pret }).listen(Number(e.PORT ?? 8791), e.HOTE ?? "127.0.0.1");
  console.error(JSON.stringify({ niveau: "info", message: "inventaire pret", personnes: personnes.length }));
}
