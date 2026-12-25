// PLT-1057 : le compte proprietaire recoit sa propre connexion de modele vers la passerelle (personal/rakazo).
// Seuls des etats nommes sortent : jamais de valeur secrete, de cookie, de corps de reponse ni de message d'erreur.
// Le code de sortie reste 0 : un echec ne fait pas echouer la synchronisation de l'application (runbook).
import { readFileSync } from "node:fs";

const PREFIX = "RAKAZO_MODELE_PROPRIETAIRE";
const PROVIDER = "openai-compatible";
const LABEL = "Claude (passerelle)";

let step = "configuration";
let cookie = "";

function setting(name) {
  const value = process.env[name];
  if (!value) throw new Error(name);
  return value;
}

function secret(name) {
  const value = readFileSync(setting(name), "utf8").trim();
  if (!value) throw new Error(name);
  return value;
}

async function main() {
  const api = setting("RAKAZO_API_URL");
  const origin = setting("WEB_ORIGIN");
  const email = setting("OWNER_EMAIL");
  const baseUrl = setting("MODEL_BASE_URL");
  const modelId = setting("MODEL_ID");
  const password = secret("OWNER_PASSWORD_FILE");
  const apiKey = secret("MODEL_API_KEY_FILE");
  const timeout = Number(process.env.REQUEST_TIMEOUT_MS ?? 30000);

  const request = (path, init = {}) =>
    fetch(`${api}${path}`, { redirect: "error", signal: AbortSignal.timeout(timeout), ...init });
  const post = (path, body) =>
    request(path, {
      method: "POST",
      headers: { "content-type": "application/json", origin, ...(cookie ? { cookie } : {}) },
      body: JSON.stringify(body),
    });
  // Protocole RPC de l'application (oRPC) : entree et sortie sous la cle `json`.
  const rpc = async (procedure, input) => {
    const response = await post(`/rpc/${procedure}`, input === undefined ? {} : { json: input, meta: [] });
    if (!response.ok) throw new Error(procedure);
    return (await response.json()).json;
  };

  // Attente bornee de l'API, avant le seul essai de connexion.
  step = "attente-api";
  const end = Date.now() + Number(process.env.API_WAIT_MS ?? 60000);
  for (;;) {
    const up = await request("/health").then(
      (response) => response.ok,
      () => false,
    );
    if (up) break;
    if (Date.now() >= end) throw new Error(step);
    await new Promise((resolve) => setTimeout(resolve, 2000));
  }

  // Un seul essai : l'application limite les essais de connexion.
  step = "connexion";
  const signIn = await post("/api/auth/sign-in/email", { email, password, rememberMe: false });
  if (!signIn.ok) throw new Error(step);
  cookie = signIn.headers
    .getSetCookie()
    .map((line) => line.split(";", 1)[0])
    .join("; ");
  if (!cookie) throw new Error(step);

  try {
    step = "lecture";
    const credentials = await rpc("models/credentials");
    const existing = credentials.find(
      (item) =>
        item.provider === PROVIDER &&
        (item.label === LABEL ||
          (item.baseUrl === baseUrl && (item.modelId === modelId || item.enabledModelIds?.includes(modelId)))),
    );

    let credentialId = existing?.id;
    if (!existing) {
      step = "creation";
      const saved = await rpc("models/connect", {
        provider: PROVIDER,
        baseUrl,
        apiKey,
        modelId,
        label: LABEL,
        contextWindow: 96000,
        // Un quart du contexte : sinon une reponse coupee a un jeton (docs/operations/rakazo-plt-985.md).
        maxTokens: 24000,
        supportsImages: true,
        // null : une connexion de plus. Sans ce champ, la derniere connexion du meme fournisseur serait ecrasee.
        credentialId: null,
        makeDefault: true,
        scope: "account",
      });
      credentialId = saved.id;
      if (!credentialId) throw new Error(step);
    }

    // Connexion nouvelle : les deux roles la prennent (le principal par makeDefault). Connexion deja la :
    // seul un role sans choix est complete (reprise d'un essai interrompu), un choix en place reste.
    const roles = existing ? ["main", "approval"] : ["approval"];
    for (const role of roles) {
      step = role === "main" ? "role-principal" : "role-approbation";
      if (existing && (await rpc("models/role", { role, scope: "account" })).primary) continue;
      await rpc("models/setRole", {
        role,
        primary: { provider: PROVIDER, modelId, credentialId },
        scope: "account",
      });
    }
    // Connexion deja la, sans lecture des photos : option « Supports images » du modele, par son reglage natif.
    // Ce reglage remplace tous ceux du modele : les limites en service sont reprises, sinon rien n'est ecrit.
    // La cle ne repart pas. Apres les roles : un echec ici ne bloque pas leur reprise.
    const serves = existing?.modelId === modelId || existing?.enabledModelIds?.includes(modelId);
    if (serves && !existing.visionModelIds?.includes(modelId)) {
      step = "images";
      const settings = existing.modelSettings?.[modelId] ?? existing.modelDefaults?.[modelId];
      if (!settings?.contextWindow) throw new Error(step);
      await rpc("models/saveModelSettings", { credentialId, modelId, settings: { ...settings, images: true } });
      console.log("RAKAZO_MODELE_IMAGES=POSEES");
    }
    console.log(`${PREFIX}=${existing ? "DEJA_PRESENT" : "CREE"}`);
  } finally {
    // La session ouverte par ce Job ne lui survit pas ; un echec ici ne change pas l'etat rendu.
    await post("/api/auth/sign-out", {}).catch(() => undefined);
  }
}

main().catch(() => console.error(`error ${PREFIX}=ECHEC ${step}`));
