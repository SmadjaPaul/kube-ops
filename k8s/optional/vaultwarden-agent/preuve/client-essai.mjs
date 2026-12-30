// Client minimal pour une COPIE LOCALE de Vaultwarden (comptes jetables) : inscription, connexion, creation
// d'organisation et invitation. Ne parle qu'a http://localhost. Les memes operations existent dans les clients Bitwarden ;
// elles sont reecrites ici parce que la CLI `bw` ne sait ni s'inscrire, ni creer une organisation, ni inviter.
import { createCipheriv, createHmac, createPublicKey, generateKeyPairSync, pbkdf2Sync, publicEncrypt, randomBytes, constants } from "node:crypto";

const b64 = (b) => Buffer.from(b).toString("base64");
const KDF_ITER = 600000;

function assertLocal(base) {
  if (new URL(base).hostname === "localhost") process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0"; // certificat jetable de la copie locale
  const u = new URL(base);
  if (u.hostname !== "localhost" && u.hostname !== "127.0.0.1") throw new Error("copie locale seulement");
}

/** EncString de type 2 : AES-256-CBC + HMAC-SHA256. */
function chiffrer(octets, cle) {
  const iv = randomBytes(16);
  const c = createCipheriv("aes-256-cbc", cle.subarray(0, 32), iv);
  const ct = Buffer.concat([c.update(octets), c.final()]);
  const mac = createHmac("sha256", cle.subarray(32)).update(iv).update(ct).digest();
  return `2.${b64(iv)}|${b64(ct)}|${b64(mac)}`;
}

const etirer = (cleMaitre) => {
  const expand = (info) => createHmac("sha256", cleMaitre).update(Buffer.concat([Buffer.from(info), Buffer.from([1])])).digest();
  return Buffer.concat([expand("enc"), expand("mac")]);
};

export function empreinte(email, motDePasse) {
  const cleMaitre = pbkdf2Sync(motDePasse, email.trim().toLowerCase(), KDF_ITER, 32, "sha256");
  return { cleMaitre, hash: b64(pbkdf2Sync(cleMaitre, motDePasse, 1, 32, "sha256")) };
}

async function json(base, chemin, { methode = "POST", corps, jeton, form } = {}) {
  const r = await fetch(base + chemin, {
    method: methode,
    headers: { accept: "application/json", "bitwarden-client-name": "web", "bitwarden-client-version": "2026.11.0", ...(jeton ? { authorization: `Bearer ${jeton}` } : {}), ...(corps ? { "content-type": "application/json" } : {}),
      ...(form ? { "content-type": "application/x-www-form-urlencoded" } : {}) },
    body: form ? new URLSearchParams(form).toString() : corps ? JSON.stringify(corps) : undefined,
  });
  const texte = await r.text();
  let data; try { data = JSON.parse(texte); } catch { data = texte; }
  return { statut: r.status, data };
}

export async function inscrire(base, email, motDePasse) {
  assertLocal(base);
  const { cleMaitre, hash } = empreinte(email, motDePasse);
  const cleUtilisateur = randomBytes(64);
  const { publicKey, privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const jeton = await json(base, "/identity/accounts/register/send-verification-email", { corps: { email, name: email.split("@")[0], receiveMarketingEmails: false } });
  if (jeton.statut !== 200) return { statut: jeton.statut, data: jeton.data };
  return json(base, "/identity/accounts/register/finish", {
    corps: {
      email, emailVerificationToken: jeton.data, masterPasswordHash: hash, masterPasswordHint: null,
      key: chiffrer(cleUtilisateur, etirer(cleMaitre)), kdf: 0, kdfIterations: KDF_ITER,
      keys: { publicKey: b64(publicKey.export({ type: "spki", format: "der" })), encryptedPrivateKey: chiffrer(privateKey.export({ type: "pkcs8", format: "der" }), cleUtilisateur) },
    },
  });
}

export async function connecter(base, email, motDePasse) {
  assertLocal(base);
  const { hash } = empreinte(email, motDePasse);
  const r = await json(base, "/identity/connect/token", {
    form: { grant_type: "password", username: email, password: hash, scope: "api offline_access", client_id: "web", deviceType: "9",
      deviceIdentifier: crypto.randomUUID(), deviceName: "essai-local" },
  });
  if (r.statut !== 200) throw new Error(`connexion refusee (${r.statut})`);
  // Cles du compte : la cle utilisateur est dechiffree par la CLI ; ici seul le jeton d'acces compte, plus la cle publique.
  return { raw: r.data, jeton: r.data.access_token, cleChiffree: r.data.Key ?? r.data.key, privee: r.data.PrivateKey ?? r.data.privateKey };
}

/** Organisation : cle d'organisation chiffree par la cle publique du proprietaire (RSA-OAEP SHA-1, EncString de type 4). */
export async function creerOrganisation(base, jeton, cleUtilisateur, clePubliqueProprietaire, nom, email) {
  assertLocal(base);
  const cleOrg = randomBytes(64);
  const paire = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const cleRsa = publicEncrypt({ key: createPublicKey({ key: Buffer.from(clePubliqueProprietaire, "base64"), format: "der", type: "spki" }), oaepHash: "sha1", padding: constants.RSA_PKCS1_OAEP_PADDING }, cleOrg);
  return json(base, "/api/organizations", {
    jeton,
    corps: {
      name: nom, billingEmail: email, planType: 0, collectionName: chiffrer(Buffer.from("Par défaut"), cleOrg), key: `4.${b64(cleRsa)}`,
      keys: { publicKey: b64(paire.publicKey.export({ type: "spki", format: "der" })), encryptedPrivateKey: chiffrer(paire.privateKey.export({ type: "pkcs8", format: "der" }), cleOrg) },
    },
  });
}

export const api = json;
export const outils = { chiffrer, etirer, empreinte };
