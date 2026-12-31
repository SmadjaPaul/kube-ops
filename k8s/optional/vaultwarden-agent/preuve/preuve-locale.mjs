#!/usr/bin/env node
// Preuve locale rejouable : Vaultwarden 1.38.0 (reglages du service : inscription et invitations fermees), une
// organisation, trois membres, deux collections « Agent/<slug> », un compte de LECTURE, puis l'inventaire.
// Comptes jetables, mots de passe aleatoires, aucune donnee reelle, rien n'ecoute hors de 127.0.0.1.
//
//   VAULTWARDEN_BIN=... WEB_VAULT_DIR=... BW_BIN=... node preuve-locale.mjs
//
// VAULTWARDEN_BIN : binaire de la version du service (cargo build --release --features sqlite, tag 1.38.0).
// WEB_VAULT_DIR   : dossier web-vault de l'image vaultwarden/web-vault de la meme version (le serveur le veut au demarrage).
// BW_BIN          : CLI Bitwarden (npm i @bitwarden/cli), qui exige HTTPS : un certificat jetable est cree par openssl.
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { api, connecter, creerOrganisation, inscrire } from "./client-essai.mjs";
import { cle, inventaire, lanceur, personnesParCle, serveur } from "../inventaire.mjs";

const { VAULTWARDEN_BIN, WEB_VAULT_DIR, BW_BIN } = process.env;
for (const [k, v] of Object.entries({ VAULTWARDEN_BIN, WEB_VAULT_DIR, BW_BIN })) if (!v) throw new Error(`${k} manque`);
const T = mkdtempSync(join(tmpdir(), "vw-preuve-"));
const PORT = 18099, base = `https://localhost:${PORT}`;
const cert = join(T, "c.pem"), kpem = join(T, "k.pem");
execFileSync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", kpem, "-out", cert, "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1"], { stdio: "ignore" });

mkdirSync(join(T, "data"));
const lancer = (signups) => spawn(VAULTWARDEN_BIN, [], { stdio: "ignore", env: { PATH: process.env.PATH, DATA_FOLDER: join(T, "data"), WEB_VAULT_FOLDER: WEB_VAULT_DIR, ROCKET_ADDRESS: "127.0.0.1", ROCKET_PORT: String(PORT),
  ROCKET_TLS: `{certs="${cert}",key="${kpem}"}`, DOMAIN: base, SIGNUPS_ALLOWED: String(signups), INVITATIONS_ALLOWED: "false", SENDS_ALLOWED: "false", USER_ATTACHMENT_LIMIT: "0", ORG_ATTACHMENT_LIMIT: "0", LOG_LEVEL: "error" } });
const attendre = async () => { for (let i = 0; i < 50; i++) { try { if ((await fetch(`${base}/alive`)).ok) return; } catch {} await new Promise((r) => setTimeout(r, 200)); } throw new Error("serveur muet"); };
process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0"; // certificat jetable, copie locale

const mdp = () => randomBytes(18).toString("base64url");
const compte = Object.fromEntries(["proprietaire", "lecture", "alice", "bob"].map((n) => [n, { email: `${n}@essai.test`, mdp: mdp() }]));
const enc = (o) => Buffer.from(JSON.stringify(o)).toString("base64");
const client = (n) => {
  const dir = join(T, `bw-${n}`); mkdirSync(dir, { mode: 0o700 }); writeFileSync(`${dir}.mdp`, compte[n].mdp, { mode: 0o600 });
  const env = { PATH: process.env.PATH, HOME: T, BITWARDENCLI_APPDATA_DIR: dir, NODE_EXTRA_CA_CERTS: cert };
  const run = (a, e = {}) => execFileSync(BW_BIN, [...a, "--nointeraction"], { env: { ...env, ...e }, encoding: "utf8", input: "", maxBuffer: 1 << 26 });
  run(["config", "server", base]); run(["login", compte[n].email, "--passwordfile", `${dir}.mdp`, "--raw"]);
  const session = run(["unlock", "--passwordfile", `${dir}.mdp`, "--raw"]).trim();
  run(["sync", "--force"], { BW_SESSION: session });
  return { session, env, bw: (a) => run(a, { BW_SESSION: session }) };
};

let vw = lancer(true);
const pas = (msg) => console.log(`PASS ${msg}`);
try {
  await attendre();
  for (const n of Object.keys(compte)) assert.equal((await inscrire(base, compte[n].email, compte[n].mdp)).statut, 200);
  const prop = await connecter(base, compte.proprietaire.email, compte.proprietaire.mdp);
  const org = (await creerOrganisation(base, prop.jeton, null, prop.raw.AccountKeys.publicKeyEncryptionKeyPair.publicKey, "Famille", compte.proprietaire.email)).data.id;
  vw.kill(); await new Promise((r) => setTimeout(r, 500)); vw = lancer(false); await attendre(); // reglages du service : inscription fermee
  const p2 = await connecter(base, compte.proprietaire.email, compte.proprietaire.mdp);
  assert.equal((await api(base, "/identity/accounts/register/send-verification-email", { corps: { email: "intrus@essai.test", name: "x", receiveMarketingEmails: false } })).statut, 400);
  pas("inscription fermee : un nouveau compte est refuse");
  assert.equal((await api(base, `/api/organizations/${org}/users/invite`, { jeton: p2.jeton, corps: { emails: ["alice@essai.test", "bob@essai.test", "lecture@essai.test"], type: 2, collections: [], groups: [], permissions: {} } })).statut, 200);
  const inconnu = await api(base, `/api/organizations/${org}/users/invite`, { jeton: p2.jeton, corps: { emails: ["inconnu@essai.test"], type: 2, collections: [], groups: [], permissions: {} } });
  assert.equal(inconnu.statut, 400);
  pas("inscription et invitations fermees : on invite un compte EXISTANT, pas une adresse sans compte");

  const P = client("proprietaire");
  for (const m of JSON.parse(P.bw(["list", "org-members", "--organizationid", org])).filter((m) => m.status === 1)) P.bw(["confirm", "org-member", m.id, "--organizationid", org]);
  const membres = JSON.parse(P.bw(["list", "org-members", "--organizationid", org]));
  const id = Object.fromEntries(membres.map((m) => [m.email.split("@")[0], m.id]));
  const coll = (name, users) => JSON.parse(P.bw(["create", "org-collection", enc({ organizationId: org, name, externalId: null, groups: [], users }), "--organizationid", org]));
  const droit = (n, ro) => ({ id: id[n], readOnly: ro, hidePasswords: false, manage: false });
  const ca = coll("Agent/alice", [droit("alice", false), droit("lecture", true)]);
  const cb = coll("Agent/bob", [droit("bob", false), droit("lecture", true)]);
  coll("Famille", [droit("alice", false)]); // le compte de lecture n'y a pas acces
  const item = (nom, user, c, fields) => ({ organizationId: org, collectionIds: [c], folderId: null, type: 1, name: nom, notes: "NOTE-TEMOIN",
    fields: [{ name: "pin", value: "CHAMP-TEMOIN", type: 1 }, ...(fields ?? [])], login: { uris: [{ match: null, uri: `https://${nom.toLowerCase().replace(/\W/g, "")}.example.test/login?jeton=URL-TEMOIN` }], username: user, password: "MOT-DE-PASSE-TEMOIN", totp: "TOTP-TEMOIN" } });
  const A = client("alice"), B = client("bob");
  for (const o of [item("Boutique", "alice@mail.test", ca.id), item("Forum", "alice_pseudo", ca.id, [{ name: "agent", value: "site", type: 0 }]), item("Cache", "alice@mail.test", ca.id, [{ name: "agent", value: "non", type: 0 }])]) A.bw(["create", "item", enc(o)]);
  B.bw(["create", "item", enc(item("Banque", "bob@mail.test", cb.id))]);
  B.bw(["create", "item", enc({ organizationId: null, collectionIds: [], folderId: null, type: 1, name: "PriveBob", login: { username: "bob-prive", password: "MOT-DE-PASSE-TEMOIN", uris: [{ uri: "https://prive.example.test" }] } })]);

  const L = client("lecture");
  const vus = JSON.parse(L.bw(["list", "collections"])).map((c) => c.name).sort();
  assert.deepEqual(vus, ["Agent/alice", "Agent/bob"]);
  assert.ok(!JSON.parse(L.bw(["list", "items"])).some((i) => i.name === "PriveBob"));
  pas("le compte de lecture ne voit que les collections « Agent/* » : ni « Famille », ni l'element prive de Bob");

  const table = personnesParCle("graine-essai", [{ slug: "alice", sujet: "sub-a" }, { slug: "bob", sujet: "sub-b" }]);
  const run = lanceur(BW_BIN, { ...L.env, BW_SESSION: L.session });
  const srv = serveur({ table, lire: inventaire(run), pret: async () => true }); await new Promise((r) => srv.listen(0, "127.0.0.1", r));
  const url = `http://127.0.0.1:${srv.address().port}/v1/inventaire`;
  const get = async (k) => { const r = await fetch(url, { headers: k ? { authorization: `Bearer ${k}` } : {} }); return { statut: r.status, texte: await r.text() }; };
  const ra = await get(cle("graine-essai", "sub-a")), rb = await get(cle("graine-essai", "sub-b"));
  const ja = JSON.parse(ra.texte), jb = JSON.parse(rb.texte);
  assert.deepEqual(ja.comptes.map((c) => c.nom).sort(), ["Boutique", "Forum"]); assert.equal(ja.masques, 1);
  assert.deepEqual(jb.comptes.map((c) => c.nom), ["Banque"]);
  assert.equal(ja.comptes.find((c) => c.nom === "Forum").identifiant, undefined);
  assert.equal(ja.comptes.find((c) => c.nom === "Boutique").identifiant, "alice@mail.test");
  assert.deepEqual(ja.comptes.find((c) => c.nom === "Boutique").sites, ["boutique.example.test"]);
  for (const t of ["TEMOIN", "otpauth", "prive", "Famille"]) assert.ok(!ra.texte.includes(t) && !rb.texte.includes(t), `fuite ${t}`);
  assert.equal((await get()).statut, 401); assert.equal((await get(cle("graine-essai", "sub-c"))).statut, 401);
  pas("chaque personne ne voit que sa collection ; aucun secret, note, champ, code ni chemin d'adresse dans la reponse ; cle absente ou inconnue : 401");

  const it = JSON.parse(A.bw(["list", "items", "--search", "Boutique"]))[0];
  A.bw(["delete", "item", it.id]);
  A.bw(["create", "item", enc(item("Nouveau", "alice@mail.test", ca.id))]);
  await new Promise((r) => setTimeout(r, 5500)); // la synchronisation est limitee a une toutes les 5 s
  const apres = JSON.parse((await get(cle("graine-essai", "sub-a"))).texte);
  assert.deepEqual(apres.comptes.map((c) => c.nom).sort(), ["Forum", "Nouveau"]);
  pas("libre-service : une entree retiree disparait, une entree ajoutee apparait, en moins de 6 s");
  srv.close();
  console.log("PREUVE_LOCALE=PASS");
} finally { vw.kill(); }
