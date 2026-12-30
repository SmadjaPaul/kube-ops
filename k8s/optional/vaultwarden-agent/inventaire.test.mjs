// Essais de l'inventaire : aucune dependance, `node --test`. Les secrets de temoin ne doivent JAMAIS sortir.
import assert from "node:assert/strict";
import { test } from "node:test";
import { cle, hotes, identifier, inventaire, niveau, personnesParCle, projeter } from "./inventaire.mjs";

const TEMOIN = ["MOT-DE-PASSE-TEMOIN", "TOTP-TEMOIN", "NOTE-TEMOIN", "CHAMP-TEMOIN", "NUMERO-CARTE-TEMOIN", "https://x.example/chemin?jeton=URL-TEMOIN"];
const item = (o) => ({
  id: "11111111-1111-1111-1111-111111111111", type: 1, name: "Banque du coin", collectionIds: ["C1"], deletedDate: null,
  revisionDate: "2026-12-01T10:00:00.000Z", notes: "NOTE-TEMOIN",
  login: { username: "alice@example.test", password: "MOT-DE-PASSE-TEMOIN", totp: "TOTP-TEMOIN",
    uris: [{ uri: "https://www.example.test/connexion?x=1" }, { uri: "androidapp://com.example" }, { uri: "https://x.example/chemin?jeton=URL-TEMOIN" }] },
  fields: [{ name: "secret", value: "CHAMP-TEMOIN", type: 1 }], card: { number: "NUMERO-CARTE-TEMOIN" }, attachments: [{ id: "a" }],
  ...o,
});

test("aucune valeur secrete ne sort, quel que soit le niveau", () => {
  for (const champs of [[], [{ name: "Agent", value: "site" }]]) {
    const { comptes } = projeter([item({ fields: [{ name: "secret", value: "CHAMP-TEMOIN" }, ...champs] })], "C1", "alice");
    const sortie = JSON.stringify(comptes);
    for (const t of TEMOIN) assert.ok(!sortie.includes(t), `fuite : ${t}`);
  }
});

test("liste fermee de champs", () => {
  const [c] = projeter([item({})], "C1", "alice").comptes;
  assert.deepEqual(Object.keys(c).sort(), ["identifiant", "modifie", "nom", "partage", "ref", "sites"]);
  const [s] = projeter([item({ fields: [{ name: "agent", value: "SITE" }] })], "C1", "alice").comptes;
  assert.deepEqual(Object.keys(s).sort(), ["modifie", "nom", "partage", "ref", "sites"]);
  assert.equal(s.partage, "site");
});

test("sites : noms d'hote seulement, sans chemin ni parametre", () => {
  assert.deepEqual(hotes(item({}).login.uris), ["www.example.test", "x.example"]);
  assert.deepEqual(hotes(undefined), []);
});

test("niveau « non » masque l'entree et la compte", () => {
  const r = projeter([item({ fields: [{ name: "Agent", value: "non" }] })], "C1", "alice");
  assert.equal(r.comptes.length, 0);
  assert.equal(r.masques, 1);
  assert.equal(niveau(item({ fields: [{ name: "agent", value: "n'importe quoi" }] })), "identifiant");
});

test("seuls les identifiants de la collection de la personne, ni cartes, ni notes, ni corbeille", () => {
  const r = projeter([item({ type: 3 }), item({ type: 2 }), item({ deletedDate: "2026-12-02" }), item({ collectionIds: ["AUTRE"] }), item({})], "C1", "alice");
  assert.equal(r.comptes.length, 1);
});

test("cle par personne : forme sha256(graine:coffre:sujet), refus sans cle ou avec la cle d'un autre", () => {
  const table = personnesParCle("graine-essai", [{ slug: "alice", sujet: "sub-a" }, { slug: "bob", sujet: "sub-b" }]);
  assert.equal(identifier(table, `Bearer ${cle("graine-essai", "sub-a")}`), "alice");
  assert.equal(identifier(table, `Bearer ${cle("graine-essai", "sub-b")}`), "bob");
  assert.equal(identifier(table, `Bearer ${cle("autre-graine", "sub-a")}`), null);
  assert.equal(identifier(table, undefined), null);
  assert.equal(identifier(table, "Bearer court"), null);
  assert.throws(() => personnesParCle("g", [{ slug: "A B", sujet: "x" }]));
});

test("une personne ne voit que sa collection, meme si le compte de lecture en voit d'autres", async () => {
  const appels = [];
  const run = async (args) => {
    appels.push(args.join(" "));
    if (args[0] === "sync") return "";
    if (args[0] === "list" && args[1] === "collections")
      return JSON.stringify([{ id: "CA", name: "Agent/alice" }, { id: "CB", name: "Agent/bob" }, { id: "CF", name: "Famille" }]);
    if (args[0] === "list" && args[1] === "items") {
      const collection = args[3];
      const elements = [item({ collectionIds: [collection], name: "de " + collection })];
      return JSON.stringify(elements);
    }
    throw new Error("commande inattendue");
  };
  const lire = inventaire(run);
  assert.equal((await lire("alice")).comptes[0].nom, "de CA");
  assert.equal((await lire("bob")).comptes[0].nom, "de CB");
  assert.equal((await lire("carol")).collection_trouvee, false);
  assert.ok(!appels.some((a) => /^(get|export|edit|create|delete|move|restore|share|confirm)/.test(a)), "aucune commande d'ecriture ni de lecture de valeur");
});
